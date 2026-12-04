#include "rdp_texture.h"
#include "../../rust/include/rdp_texture.h"

#include <d3d11.h>
#include <d3d11_4.h>
#include <d3dcompiler.h>
#include <dxgi.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <wrl/client.h>

#include <array>
#include <atomic>
#include <cstring>
#include <limits>
#include <mutex>
#include <new>
#include <unordered_map>
#include <utility>
#include <vector>

namespace {
using Microsoft::WRL::ComPtr;
using Value = flutter::EncodableValue;
using Result = flutter::MethodResult<Value>;

using FrameView = PagaRdpFrameView;
using GpuSurfaceView = PagaRdpGpuSurfaceView;
using Attach = PagaRdpTextureAttach;
using AttachGpu = PagaRdpTextureAttachGpu;
using Detach = PagaRdpTextureDetach;

constexpr size_t kCpuPoolSize = 3;
constexpr size_t kMaxGpuCacheEntries = 8;
// ANGLE validates the DXGI shared handle against Flutter's EGL config, which
// selects BGRA8 on D3D11. The format in the Flutter descriptor alone can't
// make an RGBA8 resource compatible with that config.
constexpr auto kSharedFormat = DXGI_FORMAT_B8G8R8A8_UNORM;

// The RDP worker composites into an RGBA UAV. Draw into a BGRA render target
// to preserve the color channels; CopyResource cannot convert these formats.
constexpr char kPresentShader[] = R"(
Texture2D<float4> source : register(t0);

float4 Vertex(uint id : SV_VertexID) : SV_Position {
  return float4(id == 1 ? 3.0 : -1.0, id == 2 ? -3.0 : 1.0, 0.0, 1.0);
}

float4 Pixel(float4 position : SV_Position) : SV_Target {
  return source.Load(int3(int2(position.xy), 0));
}
)";

template <typename Function>
Function LoadFunction(HMODULE module, const char* name) {
  const FARPROC address = GetProcAddress(module, name);
  static_assert(sizeof(Function) == sizeof(address));
  Function function = nullptr;
  std::memcpy(&function, &address, sizeof(function));
  return function;
}

struct Snapshot {
  ComPtr<ID3D11Texture2D> texture;
  ComPtr<ID3D11RenderTargetView> target;
  HANDLE handle = nullptr;
  UINT width = 0;
  UINT height = 0;
  UINT64 fence_value = 0;
  std::atomic_bool exported{false};
};

struct GpuSource {
  ComPtr<ID3D11ShaderResourceView> view;
  UINT width;
  UINT height;
};

class TextureState {
 public:
  TextureState(HWND window, ComPtr<IDXGIAdapter> adapter)
      : window_(window), adapter_(std::move(adapter)) {}
  ~TextureState() {
    if (upload_wait_) {
      SetThreadpoolWait(upload_wait_, nullptr, nullptr);
      WaitForThreadpoolWaitCallbacks(upload_wait_, TRUE);
      CloseThreadpoolWait(upload_wait_);
    }
    if (upload_ready_) CloseHandle(upload_ready_);
    if (upload_done_) CloseHandle(upload_done_);
  }

  int64_t id = -1;
  std::atomic_bool closed{false};
  std::atomic_bool notification_pending{false};

  bool UpdateGpu(const GpuSurfaceView& surface) {
    if (closed.load()) return false;
    std::lock_guard<std::mutex> lock(upload_mutex_);
    if (closed.load()) return false;
    if (surface.kind != PAGA_RDP_GPU_SURFACE_DXGI_SHARED_HANDLE ||
        surface.handle == 0 || surface.width == 0 || surface.height == 0 ||
        static_cast<size_t>(surface.width) * surface.height > 16777216) {
      return false;
    }
    if (!InitializeDevice()) return false;
    if (FAILED(device_->GetDeviceRemovedReason())) return false;

    if (surface.generation != gpu_generation_) {
      gpu_cache_.clear();
      gpu_generation_ = surface.generation;
    }

    auto source = gpu_cache_.find(surface.handle);
    if (source == gpu_cache_.end()) {
      ComPtr<ID3D11Texture2D> opened;
      HANDLE shared_handle =
          reinterpret_cast<HANDLE>(static_cast<uintptr_t>(surface.handle));
      if (FAILED(device_->OpenSharedResource(
              shared_handle, IID_PPV_ARGS(opened.GetAddressOf()))) || !opened) {
        return false;
      }
      D3D11_TEXTURE2D_DESC desc{};
      opened->GetDesc(&desc);
      if (desc.Width != surface.width || desc.Height != surface.height ||
          desc.Format != DXGI_FORMAT_R8G8B8A8_UNORM) {
        return false;
      }
      GpuSource input{{}, desc.Width, desc.Height};
      if (FAILED(device_->CreateShaderResourceView(
              opened.Get(), nullptr, input.view.GetAddressOf()))) {
        return false;
      }
      if (gpu_cache_.size() >= kMaxGpuCacheEntries) {
        gpu_cache_.clear();
      }
      source = gpu_cache_.emplace(surface.handle, std::move(input)).first;
    }
    if (source->second.width != surface.width ||
        source->second.height != surface.height || !InitializePresentShaders()) {
      return false;
    }

    // Keep worker resources away from ANGLE. The worker retains the shared
    // source until this copy finishes and the next frame request arrives.
    if (!ReserveUpload()) return false;
    auto destination = AcquireCpuSlot(surface.width, surface.height, submitted_.get());
    if (!destination) return false;
    if (!destination->target &&
        FAILED(device_->CreateRenderTargetView(destination->texture.Get(), nullptr,
                                               destination->target.GetAddressOf()))) {
      return false;
    }
    const D3D11_VIEWPORT viewport{0.0f, 0.0f, static_cast<float>(surface.width),
                                 static_cast<float>(surface.height), 0.0f, 1.0f};
    context_->RSSetViewports(1, &viewport);
    context_->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    context_->VSSetShader(present_vertex_.Get(), nullptr, 0);
    context_->PSSetShader(present_pixel_.Get(), nullptr, 0);
    context_->PSSetShaderResources(0, 1, source->second.view.GetAddressOf());
    context_->OMSetRenderTargets(1, destination->target.GetAddressOf(), nullptr);
    context_->Draw(3, 0);
    ID3D11ShaderResourceView* unbound = nullptr;
    context_->PSSetShaderResources(0, 1, &unbound);
    context_->OMSetRenderTargets(0, nullptr, nullptr);
    return FinishUpload(std::move(destination), true);
  }

  bool Update(const FrameView& frame) {
    if (closed.load()) return false;
    std::lock_guard<std::mutex> lock(upload_mutex_);
    if (closed.load()) return false;
    if (upload_failed_) return false;
    if (frame.rgba_len == 0) return submitted_ != nullptr;
    if (!PagaRdpFrameHasValidPixels(&frame)) return false;
    const bool full = PagaRdpFrameIsFull(&frame);
    auto previous = submitted_;
    const bool resized =
        !previous || previous->width != frame.width || previous->height != frame.height;
    if (resized && !full) return false;
    if (!InitializeDevice()) return false;

    if (!ReserveUpload()) return false;
    auto next = AcquireCpuSlot(frame.width, frame.height, previous.get());
    if (!next) return false;

    if (full) {
      UploadPixels(next->texture.Get(), frame, nullptr, 0, 0, frame.width,
                   frame.height);
    } else {
      // Copy the previous submission even if it is not yet visible. Both
      // copies are ordered by the same D3D11 immediate context.
      context_->CopyResource(next->texture.Get(), previous->texture.Get());
      for (size_t i = 0; i < frame.tile_count; ++i) {
        const auto& tile = frame.tiles[i];
        const D3D11_BOX box{tile.x,
                            tile.y,
                            0,
                            static_cast<UINT>(tile.x) + tile.width,
                            static_cast<UINT>(tile.y) + tile.height,
                            1};
        UploadPixels(next->texture.Get(), frame, &box, tile.source_x,
                     tile.source_y, tile.width, tile.height);
      }
    }

    // Wait for first paint and geometry changes so the metadata cannot
    // advertise a new size while Flutter still sees the previous size.
    return FinishUpload(std::move(next), resized);
  }

  std::shared_ptr<Snapshot> SnapshotForRaster() const {
    return std::atomic_load(&latest_);
  }

 private:
  void UploadPixels(ID3D11Texture2D* texture, const FrameView& frame,
                    const D3D11_BOX* box, UINT source_x, UINT source_y,
                    UINT width, UINT height) {
    const auto source_stride = static_cast<UINT>(PagaRdpFrameSourceStride(&frame));
    const auto* pixels = frame.rgba + static_cast<size_t>(source_y) * source_stride +
                         source_x * 4u;
    if (frame.pixel_format == PAGA_RDP_PIXEL_BGRA8888) {
      context_->UpdateSubresource(texture, 0, box, pixels, source_stride, 0);
      return;
    }
    const UINT pitch = width * 4u;
    const size_t bytes = static_cast<size_t>(pitch) * height;
    if (bgra_.size() < bytes) bgra_.resize(bytes);
    // Pack just the dirty rectangle. In particular, a tile need not start
    // at (0, 0) in the worker's RGBA atlas.
    for (UINT y = 0; y < height; ++y) {
      const auto* input = pixels + static_cast<size_t>(y) * source_stride;
      auto* output = bgra_.data() + static_cast<size_t>(y) * pitch;
      for (UINT i = 0; i < pitch; i += 4) {
        output[i] = input[i + 2];
        output[i + 1] = input[i + 1];
        output[i + 2] = input[i];
        output[i + 3] = input[i + 3];
      }
    }
    context_->UpdateSubresource(texture, 0, box, bgra_.data(), pitch, 0);
  }

  bool InitializePresentShaders() {
    if (present_vertex_ && present_pixel_) return true;
    ComPtr<ID3DBlob> vertex, pixel;
    return SUCCEEDED(D3DCompile(kPresentShader, sizeof(kPresentShader) - 1,
                               nullptr, nullptr, nullptr, "Vertex", "vs_4_0",
                               0, 0, vertex.GetAddressOf(), nullptr)) &&
           SUCCEEDED(D3DCompile(kPresentShader, sizeof(kPresentShader) - 1,
                               nullptr, nullptr, nullptr, "Pixel", "ps_4_0",
                               0, 0, pixel.GetAddressOf(), nullptr)) &&
           SUCCEEDED(device_->CreateVertexShader(
               vertex->GetBufferPointer(), vertex->GetBufferSize(), nullptr,
               present_vertex_.ReleaseAndGetAddressOf())) &&
           SUCCEEDED(device_->CreatePixelShader(
               pixel->GetBufferPointer(), pixel->GetBufferSize(), nullptr,
               present_pixel_.ReleaseAndGetAddressOf()));
  }

  bool Publish(const std::shared_ptr<Snapshot>& snapshot) {
    if (closed.load()) return false;
    std::atomic_store(&latest_, snapshot);
    return notification_pending.exchange(true) ||
           PostMessageW(window_, RdpTextureRegistry::kFrameMessage,
                        static_cast<WPARAM>(id), 0) != 0;
  }

  bool WaitForFence(UINT64 value) {
    if (fence_->GetCompletedValue() < value) {
      ResetEvent(upload_done_);
      if (FAILED(fence_->SetEventOnCompletion(value, upload_done_)) ||
          WaitForSingleObject(upload_done_, 64) != WAIT_OBJECT_0) {
        return false;
      }
    }
    const UINT64 completed = fence_->GetCompletedValue();
    return completed >= value && completed != UINT64_MAX && !closed.load() &&
           SUCCEEDED(device_->GetDeviceRemovedReason());
  }

  bool ReserveUpload() {
    if (upload_failed_ || FAILED(device_->GetDeviceRemovedReason())) return false;
    // Bound in-flight writes. Backpressure is only needed when GPU work has
    // filled the ring, rather than for every damage update.
    return fence_value_ < kCpuPoolSize ||
           WaitForFence(fence_value_ - (kCpuPoolSize - 1));
  }

  bool ArmUploadWait() {
    if (upload_waiting_) return true;
    if (FAILED(fence_->SetEventOnCompletion(submitted_->fence_value, upload_ready_))) {
      return false;
    }
    upload_waiting_ = true;
    SetThreadpoolWait(upload_wait_, upload_ready_, nullptr);
    return true;
  }

  static void CALLBACK OnUploadReady(PTP_CALLBACK_INSTANCE, void* data, PTP_WAIT,
                                    TP_WAIT_RESULT) {
    auto& state = *static_cast<TextureState*>(data);
    std::lock_guard<std::mutex> lock(state.upload_mutex_);
    state.upload_waiting_ = false;
    if (state.closed.load() || !state.submitted_) return;
    if (FAILED(state.device_->GetDeviceRemovedReason())) {
      state.upload_failed_ = true;
    } else if (state.fence_->GetCompletedValue() >= state.submitted_->fence_value) {
      if (state.submitted_->fence_value > state.published_fence_) {
        state.upload_failed_ = !state.PublishCompleted();
      }
    } else {
      state.upload_failed_ = !state.ArmUploadWait();
    }
  }

  bool PublishCompleted() {
    if (!Publish(submitted_)) return false;
    published_fence_ = submitted_->fence_value;
    return true;
  }

  bool FinishUpload(std::shared_ptr<Snapshot> next, bool wait_for_copy) {
    next->fence_value = ++fence_value_;
    if (FAILED(fenced_context_->Signal(fence_.Get(), next->fence_value))) {
      return false;
    }
    context_->Flush();
    submitted_ = std::move(next);
    if (wait_for_copy) {
      return WaitForFence(submitted_->fence_value) && PublishCompleted();
    }
    const UINT64 completed = fence_->GetCompletedValue();
    if (completed == UINT64_MAX) return false;
    if (completed >= submitted_->fence_value) {
      return PublishCompleted();
    }
    return ArmUploadWait();
  }

  std::shared_ptr<Snapshot> CreateSharedTexture(UINT width, UINT height) {
    D3D11_TEXTURE2D_DESC desc{};
    desc.Width = width;
    desc.Height = height;
    desc.MipLevels = desc.ArraySize = desc.SampleDesc.Count = 1;
    desc.Format = kSharedFormat;
    desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET;
    desc.MiscFlags = D3D11_RESOURCE_MISC_SHARED;
    auto snap = std::make_shared<Snapshot>();
    if (FAILED(device_->CreateTexture2D(&desc, nullptr, snap->texture.GetAddressOf())))
      return nullptr;
    ComPtr<IDXGIResource> resource;
    if (FAILED(snap->texture.As(&resource)) ||
        FAILED(resource->GetSharedHandle(&snap->handle)) || !snap->handle)
      return nullptr;
    snap->width = width;
    snap->height = height;
    return snap;
  }

  std::shared_ptr<Snapshot> AcquireCpuSlot(UINT width, UINT height,
                                           const Snapshot* previous) {
    if (pool_width_ != width || pool_height_ != height) {
      for (auto& slot : cpu_pool_) slot.reset();
      pool_width_ = width;
      pool_height_ = height;
      cpu_pool_index_ = 0;
    }
    // Flutter releases the descriptor after binding the EGL image, before it
    // finishes sampling. Once exported, leave the underlying texture immutable.
    const UINT64 completed = fence_->GetCompletedValue();
    for (size_t attempt = 0; attempt < kCpuPoolSize; ++attempt) {
      size_t index = (cpu_pool_index_ + attempt) % kCpuPoolSize;
      auto& slot = cpu_pool_[index];
      if (!slot ||
          (slot.use_count() == 1 && slot->exported.load())) {
        slot = CreateSharedTexture(width, height);
        if (!slot) return nullptr;
      }
      if (slot.get() != previous && slot.use_count() == 1 &&
          !slot->exported.load() && slot->fence_value <= completed) {
        cpu_pool_index_ = (index + 1) % kCpuPoolSize;
        return slot;
      }
    }
    return CreateSharedTexture(width, height);
  }

  bool InitializeDevice() {
    if (device_) return fence_ && upload_done_ && upload_wait_;
    if (FAILED(D3D11CreateDevice(
            adapter_.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr,
            D3D11_CREATE_DEVICE_BGRA_SUPPORT, nullptr, 0, D3D11_SDK_VERSION,
            device_.GetAddressOf(), nullptr, context_.GetAddressOf())))
      return false;
    ComPtr<ID3D11Device5> fence_device;
    if (FAILED(device_.As(&fence_device)) ||
        FAILED(context_.As(&fenced_context_)) ||
        FAILED(fence_device->CreateFence(
            0, D3D11_FENCE_FLAG_NONE, IID_PPV_ARGS(fence_.GetAddressOf())))) {
      return false;
    }
    upload_done_ = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    upload_ready_ = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    if (upload_ready_) upload_wait_ = CreateThreadpoolWait(OnUploadReady, this, nullptr);
    return upload_done_ && upload_wait_;
  }

  HWND window_;
  ComPtr<IDXGIAdapter> adapter_;
  ComPtr<ID3D11Device> device_;
  ComPtr<ID3D11DeviceContext> context_;
  ComPtr<ID3D11DeviceContext4> fenced_context_;
  ComPtr<ID3D11Fence> fence_;
  HANDLE upload_done_ = nullptr;
  HANDLE upload_ready_ = nullptr;
  PTP_WAIT upload_wait_ = nullptr;
  UINT64 fence_value_ = 0;
  UINT64 published_fence_ = 0;
  bool upload_waiting_ = false;
  bool upload_failed_ = false;
  std::mutex upload_mutex_;
  std::array<std::shared_ptr<Snapshot>, kCpuPoolSize> cpu_pool_;
  UINT pool_width_ = 0;
  UINT pool_height_ = 0;
  size_t cpu_pool_index_ = 0;
  std::vector<uint8_t> bgra_;
  ComPtr<ID3D11VertexShader> present_vertex_;
  ComPtr<ID3D11PixelShader> present_pixel_;
  std::unordered_map<uint64_t, GpuSource> gpu_cache_;
  uint64_t gpu_generation_ = 0;
  std::shared_ptr<Snapshot> submitted_;
  std::shared_ptr<Snapshot> latest_;
};

using TextureRef = std::shared_ptr<TextureState>;

bool Submit(void* context, const FrameView* frame) noexcept {
  try {
    return frame && (*static_cast<TextureRef*>(context))->Update(*frame);
  } catch (...) {
    return false;
  }
}

bool SubmitGpu(void* context, const GpuSurfaceView* surface) noexcept {
  try {
    return surface && (*static_cast<TextureRef*>(context))->UpdateGpu(*surface);
  } catch (...) {
    return false;
  }
}

void ReleaseTexture(void* context) { delete static_cast<TextureRef*>(context); }

const FlutterDesktopGpuSurfaceDescriptor* Acquire(size_t, size_t,
                                                  void* context) {
  auto current = (*static_cast<TextureRef*>(context))->SnapshotForRaster();
  if (!current) return nullptr;
  using SnapshotRef = std::shared_ptr<Snapshot>;
  auto* retained = new (std::nothrow) SnapshotRef(current);
  if (!retained) return nullptr;
  current->exported.store(true);
  thread_local FlutterDesktopGpuSurfaceDescriptor descriptor;
  descriptor = {sizeof(descriptor),
                current->handle,
                current->width,
                current->height,
                current->width,
                current->height,
                kFlutterDesktopPixelFormatBGRA8888,
                [](void* value) { delete static_cast<SnapshotRef*>(value); },
                retained};
  return &descriptor;
}
}  // namespace

class RdpTextureRegistry::Impl {
 public:
  Impl(flutter::FlutterEngine* engine, HWND window)
      : engine_(engine),
        window_(window),
        registrar_(FlutterDesktopRegistrarGetTextureRegistrar(
            engine->GetRegistrarForPlugin("PagaShellRdpTexture"))),
        channel_(engine->messenger(), "pagashell/rdpTexture",
                 &flutter::StandardMethodCodec::GetInstance()) {
    channel_.SetMethodCallHandler([this](const flutter::MethodCall<Value>& call,
                                         std::unique_ptr<Result> result) {
      int64_t raw = -1;
      if (const Value* value = call.arguments()) {
        if (const auto* value32 = std::get_if<int32_t>(value)) raw = *value32;
        if (const auto* value64 = std::get_if<int64_t>(value)) raw = *value64;
      }
      if (raw <= 0 || raw > std::numeric_limits<uint32_t>::max()) {
        result->Error("rdp_texture", "Invalid RDP session ID");
        return;
      }
      const auto session = static_cast<uint32_t>(raw);
      if (call.method_name() == "attach") {
        result->Success(Value(Open(session)));
      } else if (call.method_name() == "detach") {
        Close(session);
        result->Success();
      } else {
        result->NotImplemented();
      }
    });
  }

  ~Impl() {
    channel_.SetMethodCallHandler(nullptr);
    while (!entries_.empty()) Close(entries_.begin()->first);
  }

  void MarkFrame(WPARAM id) {
    for (const auto& entry : entries_) {
      if (static_cast<WPARAM>(entry.second.state->id) == id) {
        entry.second.state->notification_pending.store(false);
        FlutterDesktopTextureRegistrarMarkExternalTextureFrameAvailable(
            registrar_, entry.second.state->id);
        return;
      }
    }
  }

 private:
  struct Entry {
    TextureRef state;
    TextureRef* raster_ref;
  };

  bool Open(uint32_t session) {
    if (entries_.find(session) != entries_.end()) return true;
    const HMODULE rust = GetModuleHandleW(L"rust_lib_pagashell.dll");
    if (!rust || !registrar_) return false;
    const auto attach =
        LoadFunction<Attach>(rust, "pagashell_rdp_texture_attach");
    if (!attach) return false;
    detach_ = LoadFunction<Detach>(rust, "pagashell_rdp_texture_detach");
    if (!detach_) return false;
    const auto attach_gpu =
        LoadFunction<AttachGpu>(rust, "pagashell_rdp_texture_attach_gpu");
    ComPtr<IDXGIAdapter> adapter;
    if (!engine_->GetGraphicsAdapter(adapter.GetAddressOf()) || !adapter)
      return false;
    uint64_t adapter_luid = 0;
    DXGI_ADAPTER_DESC adapter_desc{};
    if (SUCCEEDED(adapter->GetDesc(&adapter_desc))) {
      adapter_luid =
          (static_cast<uint64_t>(
               static_cast<uint32_t>(adapter_desc.AdapterLuid.HighPart))
           << 32) |
          static_cast<uint64_t>(adapter_desc.AdapterLuid.LowPart);
    }
    auto state = std::make_shared<TextureState>(window_, std::move(adapter));
    auto raster_ref = std::make_unique<TextureRef>(state);
    auto rust_ref = std::make_unique<TextureRef>(state);
    FlutterDesktopTextureInfo info{};
    info.type = kFlutterDesktopGpuSurfaceTexture;
    info.gpu_surface_config = {sizeof(FlutterDesktopGpuSurfaceTextureConfig),
                               kFlutterDesktopGpuSurfaceTypeDxgiSharedHandle,
                               Acquire, raster_ref.get()};
    state->id = FlutterDesktopTextureRegistrarRegisterExternalTexture(
        registrar_, &info);
    if (state->id < 0) return false;
    auto* registered_ref = raster_ref.release();
    if (!attach(session, state->id, rust_ref.get(), Submit, ReleaseTexture)) {
      FlutterDesktopTextureRegistrarUnregisterExternalTexture(
          registrar_, state->id, ReleaseTexture, registered_ref);
      return false;
    }
    rust_ref.release();
    if (attach_gpu && adapter_luid != 0) {
      attach_gpu(session, SubmitGpu, adapter_luid);
    }
    entries_.emplace(session, Entry{std::move(state), registered_ref});
    return true;
  }

  void Close(uint32_t session) {
    auto item = entries_.find(session);
    if (item == entries_.end()) return;
    auto& entry = item->second;
    entry.state->closed.store(true);
    detach_(session);
    FlutterDesktopTextureRegistrarUnregisterExternalTexture(
        registrar_, entry.state->id, ReleaseTexture, entry.raster_ref);
    entries_.erase(item);
  }

  flutter::FlutterEngine* engine_;
  HWND window_;
  FlutterDesktopTextureRegistrarRef registrar_;
  flutter::MethodChannel<Value> channel_;
  std::unordered_map<uint32_t, Entry> entries_;
  Detach detach_ = nullptr;
};

RdpTextureRegistry::RdpTextureRegistry(flutter::FlutterEngine* engine,
                                       HWND window)
    : impl_(std::make_unique<Impl>(engine, window)) {}
RdpTextureRegistry::~RdpTextureRegistry() = default;
void RdpTextureRegistry::MarkFrame(WPARAM texture_id) {
  impl_->MarkFrame(texture_id);
}
