#pragma once
#include <windows.h>
namespace tethercam::agent {
class Engine;
void ShowCameraControls(HWND owner, Engine& engine);
}
