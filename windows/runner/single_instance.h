#ifndef RUNNER_SINGLE_INSTANCE_H_
#define RUNNER_SINGLE_INSTANCE_H_

#include <windows.h>

inline constexpr wchar_t kSingleInstanceMutexName[] =
    L"Local\\PagaShell.SingleInstance";
inline constexpr wchar_t kActivateWindowMessageName[] =
    L"PagaShell.ActivateWindow";
inline constexpr LRESULT kSingleInstanceAck = 0x50414741;

#endif  // RUNNER_SINGLE_INSTANCE_H_
