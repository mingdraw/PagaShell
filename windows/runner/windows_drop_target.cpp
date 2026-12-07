#include "windows_drop_target.h"

#include <ole2.h>
#include <shellapi.h>

#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <string>

namespace {

std::string WideToUtf8(const std::wstring& value) {
  if (value.empty()) return {};
  const int length = WideCharToMultiByte(
      CP_UTF8, WC_ERR_INVALID_CHARS, value.data(),
      static_cast<int>(value.size()), nullptr, 0, nullptr, nullptr);
  if (length <= 0) return {};
  std::string result(static_cast<size_t>(length), '\0');
  WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, value.data(),
                      static_cast<int>(value.size()), result.data(), length,
                      nullptr, nullptr);
  return result;
}

bool HasDropFiles(IDataObject* data_object) {
  if (data_object == nullptr) return false;
  FORMATETC fmtetc{CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
  return data_object->QueryGetData(&fmtetc) == S_OK;
}

}  // namespace

class WindowsDropTarget::Impl final : public IDropTarget {
 public:
  Impl(std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel,
       HWND window_handle)
      : channel_(std::move(channel)), window_handle_(window_handle) {}

  void Detach() {
    window_handle_ = nullptr;
    has_files_ = false;
    channel_.reset();
  }

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid,
                                           void** ppvObject) override {
    if (ppvObject == nullptr) return E_POINTER;
    if (riid == IID_IUnknown || riid == IID_IDropTarget) {
      AddRef();
      *ppvObject = static_cast<IDropTarget*>(this);
      return S_OK;
    }
    *ppvObject = nullptr;
    return E_NOINTERFACE;
  }

  ULONG STDMETHODCALLTYPE AddRef() override {
    return static_cast<ULONG>(InterlockedIncrement(&ref_count_));
  }

  ULONG STDMETHODCALLTYPE Release() override {
    const LONG count = InterlockedDecrement(&ref_count_);
    if (count == 0) {
      delete this;
      return 0;
    }
    return static_cast<ULONG>(count);
  }

  HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* pDataObj, DWORD grfKeyState,
                                        POINTL pt, DWORD* pdwEffect) override {
    if (pdwEffect == nullptr) return E_INVALIDARG;
    has_files_ = window_handle_ != nullptr && HasDropFiles(pDataObj);
    const DWORD allowed = *pdwEffect;
    *pdwEffect =
        (has_files_ && (allowed & DROPEFFECT_COPY) != 0)
            ? DROPEFFECT_COPY
            : DROPEFFECT_NONE;
    if (has_files_ && channel_ && window_handle_ != nullptr) {
      POINT point{pt.x, pt.y};
      ScreenToClient(window_handle_, &point);
      channel_->InvokeMethod(
          "entered",
          std::make_unique<flutter::EncodableValue>(flutter::EncodableList{
              flutter::EncodableValue(static_cast<double>(point.x)),
              flutter::EncodableValue(static_cast<double>(point.y)),
          }));
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DragOver(DWORD grfKeyState, POINTL pt,
                                       DWORD* pdwEffect) override {
    if (pdwEffect == nullptr) return E_INVALIDARG;
    const DWORD allowed = *pdwEffect;
    *pdwEffect =
        (has_files_ && (allowed & DROPEFFECT_COPY) != 0)
            ? DROPEFFECT_COPY
            : DROPEFFECT_NONE;
    if (has_files_ && channel_ && window_handle_ != nullptr) {
      POINT point{pt.x, pt.y};
      ScreenToClient(window_handle_, &point);
      channel_->InvokeMethod(
          "updated",
          std::make_unique<flutter::EncodableValue>(flutter::EncodableList{
              flutter::EncodableValue(static_cast<double>(point.x)),
              flutter::EncodableValue(static_cast<double>(point.y)),
          }));
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DragLeave() override {
    const bool had_files = has_files_;
    has_files_ = false;
    if (had_files && channel_) {
      channel_->InvokeMethod("exited",
                             std::make_unique<flutter::EncodableValue>());
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE Drop(IDataObject* pDataObj, DWORD grfKeyState,
                                   POINTL pt, DWORD* pdwEffect) override {
    if (pdwEffect == nullptr) return E_INVALIDARG;
    const DWORD allowed = *pdwEffect;
    *pdwEffect = DROPEFFECT_NONE;
    const bool had_files = has_files_;
    has_files_ = false;

    flutter::EncodableList list;
    if (pDataObj != nullptr && window_handle_ != nullptr) {
      FORMATETC fmtetc{CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
      STGMEDIUM stgmed{};
      if (pDataObj->QueryGetData(&fmtetc) == S_OK &&
          pDataObj->GetData(&fmtetc, &stgmed) == S_OK) {
        if (stgmed.tymed == TYMED_HGLOBAL && stgmed.hGlobal != nullptr) {
          void* data = GlobalLock(stgmed.hGlobal);
          if (data != nullptr) {
            const HDROP hdrop = reinterpret_cast<HDROP>(data);
            const UINT total = DragQueryFileW(hdrop, 0xFFFFFFFF, nullptr, 0);
            const UINT count = (std::min<UINT>)(total, 65536u);
            for (UINT i = 0; i < count; ++i) {
              const UINT length = DragQueryFileW(hdrop, i, nullptr, 0);
              if (length == 0 || length > 32767u) continue;
              std::wstring wide(static_cast<size_t>(length) + 1, L'\0');
              const UINT copied =
                  DragQueryFileW(hdrop, i, wide.data(), length + 1);
              if (copied == 0) continue;
              wide.resize(copied);
              std::string utf8 = WideToUtf8(wide);
              if (!utf8.empty()) {
                list.emplace_back(std::move(utf8));
              }
            }
            GlobalUnlock(stgmed.hGlobal);
          }
        }
        ReleaseStgMedium(&stgmed);
      }
    }

    *pdwEffect =
        (!list.empty() && (allowed & DROPEFFECT_COPY) != 0)
            ? DROPEFFECT_COPY
            : DROPEFFECT_NONE;

    if ((had_files || !list.empty()) && channel_ && window_handle_ != nullptr) {
      POINT point{pt.x, pt.y};
      ScreenToClient(window_handle_, &point);
      channel_->InvokeMethod(
          "updated",
          std::make_unique<flutter::EncodableValue>(flutter::EncodableList{
              flutter::EncodableValue(static_cast<double>(point.x)),
              flutter::EncodableValue(static_cast<double>(point.y)),
          }));
      channel_->InvokeMethod(
          "performOperation",
          std::make_unique<flutter::EncodableValue>(std::move(list)));
    }
    return S_OK;
  }

 private:
  ~Impl() = default;

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  HWND window_handle_ = nullptr;
  LONG ref_count_ = 1;
  bool has_files_ = false;
};

WindowsDropTarget::WindowsDropTarget(flutter::BinaryMessenger* messenger,
                                     HWND window_handle)
    : window_handle_(window_handle) {
  if (messenger == nullptr || window_handle_ == nullptr) return;

  const HRESULT ole_hr = OleInitialize(nullptr);
  ole_initialized_ = (ole_hr == S_OK || ole_hr == S_FALSE);

  RevokeDragDrop(window_handle_);

  auto channel =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          messenger, "desktop_drop",
          &flutter::StandardMethodCodec::GetInstance());
  impl_ = new Impl(std::move(channel), window_handle_);
  if (RegisterDragDrop(window_handle_, impl_) == S_OK) {
    registered_ = true;
  } else {
    impl_->Detach();
    impl_->Release();
    impl_ = nullptr;
  }
}

WindowsDropTarget::~WindowsDropTarget() {
  if (registered_ && window_handle_ != nullptr) {
    RevokeDragDrop(window_handle_);
    registered_ = false;
  }
  if (impl_ != nullptr) {
    impl_->Detach();
    impl_->Release();
    impl_ = nullptr;
  }
  if (ole_initialized_) {
    OleUninitialize();
    ole_initialized_ = false;
  }
}
