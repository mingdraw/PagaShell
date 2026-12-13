#include "rdp_texture.h"
#include "../../rust/include/rdp_texture.h"

#include <d3d11.h>
#include <d3d11_4.h>
#include <d3dcompiler.h>
#include <dxgi.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <wrl/client.h>

#if defined(_M_X64) || defined(_M_IX86)
#include <emmintrin.h>
#endif

#include <algorithm>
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

constexpr size_t kCpuPoolSize = 5;
constexpr size_t kMaxGpuCacheEntries = 8;
// ANGLE validates the DXGI shared handle against Flutter's EGL config, which
// selects BGRA8 on D3D11. The format in the Flutter descriptor alone can't
// make an RGBA8 resource compatible with that config.
constexpr auto kSharedFormat = DXGI_FORMAT_B8G8R8A8_UNORM;

// Fallback conversion shader when a GPU surface uses RGBA8 instead of BGRA8.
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

void ConvertRgbaRowToBgra(const uint8_t* input, uint8_t* output, UINT width) {
  UINT x = 0;
#if defined(_M_X64) || defined(_M_IX86)
  const __m128i mask_ga = _mm_set1_epi32(static_cast<int>(0xFF00FF00u));
  const __m128i mask_r = _mm_set1_epi32(0x000000FF);
  const __m128i mask_b = _mm_set1_epi32(0x00FF0000);
  for (; x + 4 <= width; x += 4) {
    const __m128i px =
        _mm_loadu_si128(reinterpret_cast<const __m128i*>(input + x * 4u));
    const __m128i ga = _mm_and_si128(px, mask_ga);
    const __m128i r = _mm_slli_epi32(_mm_and_si128(px, mask_r), 16);
    const __m128i b = _mm_srli_epi32(_mm_and_si128(px, mask_b), 16);
    const __m128i bgra = _mm_or_si128(ga, _mm_or_si128(r, b));
    _mm_storeu_si128(reinterpret_cast<__m128i*>(output + x * 4u), bgra);
  }
#endif
  for (; x < width; ++x) {
    const UINT offset = x * 4u;
    output[offset] = input[offset + 2];
    output[offset + 1] = input[offset + 1];
    output[offset + 2] = input[offset];
    output[offset + 3] = input[offset + 3];
  }
}

struct SharedD3D11Device {
  ComPtr<IDXGIAdapter> adapter;
  ComPtr<ID3D11Device> device;
  ComPtr<ID3D11DeviceContext> context;
  ComPtr<ID3D11DeviceContext4> fenced_context;
  ComPtr<ID3D11VertexShader> present_vertex;
  ComPtr<ID3D11PixelShader> present_pixel;
  uint64_t generation = 0;
  std::mutex context_mutex;

  bool EnsureInitialized(IDXGIAdapter* target_adapter) {
    if (device && SUCCEEDED(device->GetDeviceRemovedReason())) {
      return context && fenced_context;
    }
    Reset();
    if (!target_adapter) return false;
    adapter = target_adapter;
    if (FAILED(D3D11CreateDevice(
            adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr,
            D3D11_CREATE_DEVICE_BGRA_SUPPORT, nullptr, 0, D3D11_SDK_VERSION,
            device.GetAddressOf(), nullptr, context.GetAddressOf()))) {
      Reset();
      return false;
    }
    ComPtr<ID3D10Multithread> multithread;
    if (SUCCEEDED(device.As(&multithread)) && multithread) {
      multithread->SetMultithreadProtected(TRUE);
    }
    if (FAILED(context.As(&fenced_context)) || !fenced_context) {
      Reset();
      return false;
    }
    ++generation;
    return true;
  }

  bool EnsurePresentShaders() {
    if (present_vertex && present_pixel) return true;
    if (!device) return false;
    ComPtr<ID3DBlob> vertex, pixel;
    return SUCCEEDED(D3DCompile(kPresentShader, sizeof(kPresentShader) - 1,
                                nullptr, nullptr, nullptr, "Vertex", "vs_4_0",
                                0, 0, vertex.GetAddressOf(), nullptr)) &&
           SUCCEEDED(D3DCompile(kPresentShader, sizeof(kPresentShader) - 1,
                                nullptr, nullptr, nullptr, "Pixel", "ps_4_0",
                                0, 0, pixel.GetAddressOf(), nullptr)) &&
           SUCCEEDED(device->CreateVertexShader(
               vertex->GetBufferPointer(), vertex->GetBufferSize(), nullptr,
               present_vertex.ReleaseAndGetAddressOf())) &&
           SUCCEEDED(device->CreatePixelShader(
               pixel->GetBufferPointer(), pixel->GetBufferSize(), nullptr,
               present_pixel.ReleaseAndGetAddressOf()));
  }

  void Reset() {
    present_pixel.Reset();
    present_vertex.Reset();
    fenced_context.Reset();
    context.Reset();
    device.Reset();
    adapter.Reset();
  }
};

// Every slot needs at most one GPU copy to catch up. Union only the changes
// since that slot's last submission, independently of raster publication.
void IncludeDamage(D3D11_BOX& bounds, const D3D11_BOX& box) {
  if (bounds.right == 0) {
    bounds = box;
    return;
  }
  bounds.left = (std::min)(bounds.left, box.left);
  bounds.top = (std::min)(bounds.top, box.top);
  bounds.right = (std::max)(bounds.right, box.right);
  bounds.bottom = (std::max)(bounds.bottom, box.bottom);
}

struct Snapshot {
  ComPtr<ID3D11Texture2D> texture;
  ComPtr<ID3D11RenderTargetView> target;
  HANDLE handle = nullptr;
  UINT width = 0;
  UINT height = 0;
  UINT64 fence_value = 0;
  D3D11_BOX missing{};  // Read and written only under upload_mutex_.
  std::atomic_bool exported{false};
  std::atomic<uint64_t> exported_epoch{0};
};

struct GpuSource {
  ComPtr<ID3D11Texture2D> texture;
  ComPtr<ID3D11ShaderResourceView> view;
  DXGI_FORMAT format = DXGI_FORMAT_UNKNOWN;
  UINT width = 0;
  UINT height = 0;
};

class TextureState {
 public:
  TextureState(HWND window, ComPtr<IDXGIAdapter> adapter,
               std::shared_ptr<SharedD3D11Device> shared_device)
      : window_(window),
        adapter_(std::move(adapter)),
        shared_device_(std::move(shared_device)) {}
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

  uint64_t CurrentPublishEpoch() const {
    return publish_epoch_.load(std::memory_order_acquire);
  }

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
              shared_handle, IID_PPV_ARGS(opened.GetAddressOf()))) ||
          !opened) {
        return false;
      }
      D3D11_TEXTURE2D_DESC desc{};
      opened->GetDesc(&desc);
      if (desc.Width != surface.width || desc.Height != surface.height ||
          (desc.Format != DXGI_FORMAT_B8G8R8A8_UNORM &&
           desc.Format != DXGI_FORMAT_R8G8B8A8_UNORM)) {
        return false;
      }
      GpuSource input{opened, {}, desc.Format, desc.Width, desc.Height};
      if (desc.Format == DXGI_FORMAT_R8G8B8A8_UNORM &&
          FAILED(device_->CreateShaderResourceView(
              opened.Get(), nullptr, input.view.GetAddressOf()))) {
        return false;
      }
      if (gpu_cache_.size() >= kMaxGpuCacheEntries) {
        gpu_cache_.clear();
      }
      source = gpu_cache_.emplace(surface.handle, std::move(input)).first;
    }
    if (source->second.width != surface.width ||
        source->second.height != surface.height) {
      return false;
    }

    // Keep worker resources away from ANGLE. The worker retains the shared
    // source until this copy finishes and the next frame request arrives.
    if (!ReserveUpload()) return false;
    auto destination =
        AcquireCpuSlot(surface.width, surface.height, submitted_.get());
    if (!destination) return false;
    const bool direct_bgra =
        source->second.format == DXGI_FORMAT_B8G8R8A8_UNORM;
    if (!direct_bgra && !destination->target &&
        FAILED(device_->CreateRenderTargetView(
            destination->texture.Get(), nullptr,
            destination->target.GetAddressOf()))) {
      return false;
    }

    {
      std::lock_guard<std::mutex> dev_lock(shared_device_->context_mutex);
      if (shared_device_->generation != device_generation_ ||
          !shared_device_->device ||
          FAILED(shared_device_->device->GetDeviceRemovedReason())) {
        return false;
      }
      if (direct_bgra) {
        shared_device_->context->CopyResource(destination->texture.Get(),
                                              source->second.texture.Get());
      } else {
        if (!shared_device_->EnsurePresentShaders()) return false;
        const D3D11_VIEWPORT viewport{0.0f,
                                      0.0f,
                                      static_cast<float>(surface.width),
                                      static_cast<float>(surface.height),
                                      0.0f,
                                      1.0f};
        shared_device_->context->RSSetViewports(1, &viewport);
        shared_device_->context->IASetPrimitiveTopology(
            D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        shared_device_->context->VSSetShader(
            shared_device_->present_vertex.Get(), nullptr, 0);
        shared_device_->context->PSSetShader(
            shared_device_->present_pixel.Get(), nullptr, 0);
        shared_device_->context->PSSetShaderResources(
            0, 1, source->second.view.GetAddressOf());
        shared_device_->context->OMSetRenderTargets(
            1, destination->target.GetAddressOf(), nullptr);
        shared_device_->context->Draw(3, 0);
        ID3D11ShaderResourceView* unbound = nullptr;
        shared_device_->context->PSSetShaderResources(0, 1, &unbound);
        shared_device_->context->OMSetRenderTargets(0, nullptr, nullptr);
      }
      if (!SignalAndFlushLocked(destination.get())) return false;
    }
    RecordDamage(destination.get(), {0, 0, 0, surface.width, surface.height, 1});
    return CompleteUpload(std::move(destination), true);
  }

  bool Update(const FrameView& frame) {
    if (closed.load()) return false;
    std::lock_guard<std::mutex> lock(upload_mutex_);
    if (closed.load()) return false;
    if (upload_failed_) return false;
    if (frame.rgba_len == 0) return submitted_ != nullptr;
    if (!PagaRdpFrameHasValidPixels(&frame)) return false;
    // Device recovery discards the old pool and its backing images.
    if (!InitializeDevice()) return false;
    const bool full = PagaRdpFrameIsFull(&frame);
    auto previous = submitted_;
    const bool resized = !previous || previous->width != frame.width ||
                         previous->height != frame.height;
    if (resized && !full) return false;
    if (!ReserveUpload()) return false;
    auto next = AcquireCpuSlot(frame.width, frame.height, previous.get());
    if (!next) return false;

    D3D11_BOX changed{};
    {
      std::lock_guard<std::mutex> dev_lock(shared_device_->context_mutex);
      if (shared_device_->generation != device_generation_ ||
          !shared_device_->device ||
          FAILED(shared_device_->device->GetDeviceRemovedReason())) {
        return false;
      }
      if (full) {
        changed = {0, 0, 0, frame.width, frame.height, 1};
        UploadPixelsLocked(next->texture.Get(), frame, nullptr, 0, 0,
                           frame.width, frame.height);
      } else {
        // The same immediate context orders all these commands, even when
        // the previous submission is still waiting for its fence.
        const auto& missing = next->missing;
        const auto& first = frame.tiles[0];
        const bool replaced =
            first.x <= missing.left && first.y <= missing.top &&
            static_cast<UINT>(first.x) + first.width >= missing.right &&
            static_cast<UINT>(first.y) + first.height >= missing.bottom;
        if (missing.right != 0 && !replaced) {
          shared_device_->context->CopySubresourceRegion(
              next->texture.Get(), 0, missing.left, missing.top, 0,
              previous->texture.Get(), 0, &missing);
        }
        for (size_t i = 0; i < frame.tile_count; ++i) {
          const auto& tile = frame.tiles[i];
          const D3D11_BOX box{tile.x,
                              tile.y,
                              0,
                              static_cast<UINT>(tile.x) + tile.width,
                              static_cast<UINT>(tile.y) + tile.height,
                              1};
          IncludeDamage(changed, box);
          UploadPixelsLocked(next->texture.Get(), frame, &box, tile.source_x,
                             tile.source_y, tile.width, tile.height);
        }
      }
      if (!SignalAndFlushLocked(next.get())) return false;
    }
    RecordDamage(next.get(), changed);

    // Wait for first paint and geometry changes so the metadata cannot
    // advertise a new size while Flutter still sees the previous size.
    return CompleteUpload(std::move(next), resized);
  }

  std::shared_ptr<Snapshot> SnapshotForRaster() const {
    return std::atomic_load(&latest_);
  }

 private:
  void RecordDamage(Snapshot* next, const D3D11_BOX& changed) {
    for (const auto& slot : cpu_pool_) {
      if (slot && slot.get() != next) IncludeDamage(slot->missing, changed);
    }
    next->missing = {};
  }

  void UploadPixelsLocked(ID3D11Texture2D* texture, const FrameView& frame,
                          const D3D11_BOX* box, UINT source_x, UINT source_y,
                          UINT width, UINT height) {
    const auto source_stride =
        static_cast<UINT>(PagaRdpFrameSourceStride(&frame));
    const auto* pixels = frame.rgba +
                         static_cast<size_t>(source_y) * source_stride +
                         source_x * 4u;
    if (frame.pixel_format == PAGA_RDP_PIXEL_BGRA8888) {
      shared_device_->context->UpdateSubresource(texture, 0, box, pixels,
                                                 source_stride, 0);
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
      ConvertRgbaRowToBgra(input, output, width);
    }
    shared_device_->context->UpdateSubresource(texture, 0, box, bgra_.data(),
                                               pitch, 0);
  }

  bool Publish(const std::shared_ptr<Snapshot>& snapshot) {
    if (closed.load()) return false;
    publish_epoch_.fetch_add(1, std::memory_order_acq_rel);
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
           device_ && SUCCEEDED(device_->GetDeviceRemovedReason());
  }

  bool ReserveUpload() {
    if (upload_failed_ || !device_ ||
        FAILED(device_->GetDeviceRemovedReason())) {
      return false;
    }
    // Bound in-flight writes. Backpressure is only needed when GPU work has
    // filled the ring, rather than for every damage update.
    return fence_value_ < kCpuPoolSize ||
           WaitForFence(fence_value_ - (kCpuPoolSize - 1));
  }

  bool ArmUploadWait() {
    if (upload_waiting_) return true;
    if (FAILED(fence_->SetEventOnCompletion(submitted_->fence_value,
                                            upload_ready_))) {
      return false;
    }
    upload_waiting_ = true;
    SetThreadpoolWait(upload_wait_, upload_ready_, nullptr);
    return true;
  }

  static void CALLBACK OnUploadReady(PTP_CALLBACK_INSTANCE, void* data,
                                     PTP_WAIT, TP_WAIT_RESULT) {
    auto& state = *static_cast<TextureState*>(data);
    std::lock_guard<std::mutex> lock(state.upload_mutex_);
    state.upload_waiting_ = false;
    if (state.closed.load() || !state.submitted_) return;
    if (!state.device_ || FAILED(state.device_->GetDeviceRemovedReason())) {
      state.upload_failed_ = true;
    } else if (state.fence_->GetCompletedValue() >=
               state.submitted_->fence_value) {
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

  bool SignalAndFlushLocked(Snapshot* next) {
    next->fence_value = ++fence_value_;
    if (FAILED(shared_device_->fenced_context->Signal(fence_.Get(),
                                                      next->fence_value))) {
      // Writes were already queued, but this frame won't become submitted_.
      // A later successful fence may make the slot eligible for reuse.
      next->missing = {0, 0, 0, next->width, next->height, 1};
      return false;
    }
    shared_device_->context->Flush();
    return true;
  }

  bool CompleteUpload(std::shared_ptr<Snapshot> next, bool wait_for_copy) {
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
    if (FAILED(device_->CreateTexture2D(
            &desc, nullptr, snap->texture.GetAddressOf()))) {
      return nullptr;
    }
    ComPtr<IDXGIResource> resource;
    if (FAILED(snap->texture.As(&resource)) ||
        FAILED(resource->GetSharedHandle(&snap->handle)) || !snap->handle) {
      return nullptr;
    }
    snap->width = width;
    snap->height = height;
    snap->missing = {0, 0, 0, width, height, 1};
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
    // finishes sampling. Reuse an exported slot only after 3 newer frames have
    // been published and its external descriptor reference count hits 1.
    const UINT64 completed = fence_->GetCompletedValue();
    const uint64_t epoch = publish_epoch_.load(std::memory_order_acquire);
    for (size_t attempt = 0; attempt < kCpuPoolSize; ++attempt) {
      size_t index = (cpu_pool_index_ + attempt) % kCpuPoolSize;
      auto& slot = cpu_pool_[index];
      if (!slot) {
        slot = CreateSharedTexture(width, height);
        if (!slot) return nullptr;
      }
      const bool safe_exported =
          !slot->exported.load(std::memory_order_acquire) ||
          epoch >= slot->exported_epoch.load(std::memory_order_acquire) + 3;
      if (slot.get() != previous && slot.use_count() == 1 &&
          slot->fence_value <= completed && safe_exported) {
        slot->exported.store(false, std::memory_order_release);
        slot->exported_epoch.store(0, std::memory_order_release);
        cpu_pool_index_ = (index + 1) % kCpuPoolSize;
        return slot;
      }
    }
    return CreateSharedTexture(width, height);
  }

  bool InitializeDevice() {
    if (!shared_device_) return false;
    ComPtr<ID3D11Device> next_device;
    uint64_t current_generation = 0;
    {
      std::lock_guard<std::mutex> dev_lock(shared_device_->context_mutex);
      if (!shared_device_->EnsureInitialized(adapter_.Get())) {
        return false;
      }
      next_device = shared_device_->device;
      current_generation = shared_device_->generation;
    }
    if (device_generation_ != current_generation ||
        device_.Get() != next_device.Get()) {
      if (upload_wait_) {
        SetThreadpoolWait(upload_wait_, nullptr, nullptr);
      }
      fence_.Reset();
      gpu_cache_.clear();
      for (auto& slot : cpu_pool_) slot.reset();
      submitted_.reset();
      std::atomic_store(&latest_, std::shared_ptr<Snapshot>{});
      fence_value_ = 0;
      published_fence_ = 0;
      upload_waiting_ = false;
      device_ = std::move(next_device);
      device_generation_ = current_generation;
    }
    if (!device_) return false;
    if (!fence_) {
      ComPtr<ID3D11Device5> fence_device;
      if (FAILED(device_.As(&fence_device)) ||
          FAILED(fence_device->CreateFence(
              0, D3D11_FENCE_FLAG_NONE, IID_PPV_ARGS(fence_.GetAddressOf())))) {
        return false;
      }
    }
    if (!upload_done_) {
      upload_done_ = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    }
    if (!upload_ready_) {
      upload_ready_ = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    }
    if (upload_ready_ && !upload_wait_) {
      upload_wait_ = CreateThreadpoolWait(OnUploadReady, this, nullptr);
    }
    return fence_ && upload_done_ && upload_wait_;
  }

  HWND window_;
  ComPtr<IDXGIAdapter> adapter_;
  std::shared_ptr<SharedD3D11Device> shared_device_;
  ComPtr<ID3D11Device> device_;
  uint64_t device_generation_ = 0;
  ComPtr<ID3D11Fence> fence_;
  HANDLE upload_done_ = nullptr;
  HANDLE upload_ready_ = nullptr;
  PTP_WAIT upload_wait_ = nullptr;
  UINT64 fence_value_ = 0;
  UINT64 published_fence_ = 0;
  std::atomic<uint64_t> publish_epoch_{0};
  bool upload_waiting_ = false;
  bool upload_failed_ = false;
  std::mutex upload_mutex_;
  std::array<std::shared_ptr<Snapshot>, kCpuPoolSize> cpu_pool_;
  UINT pool_width_ = 0;
  UINT pool_height_ = 0;
  size_t cpu_pool_index_ = 0;
  std::vector<uint8_t> bgra_;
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
  const auto& state = *static_cast<TextureRef*>(context);
  auto current = state->SnapshotForRaster();
  if (!current) return nullptr;
  using SnapshotRef = std::shared_ptr<Snapshot>;
  auto* retained = new (std::nothrow) SnapshotRef(current);
  if (!retained) return nullptr;
  current->exported_epoch.store(state->CurrentPublishEpoch(),
                                std::memory_order_release);
  current->exported.store(true, std::memory_order_release);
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
                 &flutter::StandardMethodCodec::GetInstance()),
        shared_device_(std::make_shared<SharedD3D11Device>()) {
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
    std::lock_guard<std::mutex> dev_lock(shared_device_->context_mutex);
    shared_device_->Reset();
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
    auto state = std::make_shared<TextureState>(window_, std::move(adapter),
                                                shared_device_);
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
  std::shared_ptr<SharedD3D11Device> shared_device_;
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
