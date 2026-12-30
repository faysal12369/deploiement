#ifndef RUNNER_SHELL_DIALOGS_H_
#define RUNNER_SHELL_DIALOGS_H_

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>

#include <memory>

// "pick": the Windows folder, open and save dialogs, over |owner|. Arguments:
// kind (folder | open | openMany | save), title, folder (where it starts),
// name (save) and filter ("PHP|*.php|All files|*.*"). Answers the list of the
// paths chosen, empty when cancelled.
// "recycle": a list of paths to the Recycle Bin of Windows. Answers a bool.
void HandleShellCall(
    HWND owner, const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

#endif  // RUNNER_SHELL_DIALOGS_H_
