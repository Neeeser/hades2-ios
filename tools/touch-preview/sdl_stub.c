// SDL joystick calls that TouchControls.m makes, replaced by a log line per button or stick change,
// so the preview app shows exactly what the game would receive.
#include "SDL.h"
#include <stdio.h>
#include <string.h>
static const char *Name(int b)
{
    static const char *n[] = { "A", "B", "X", "Y", "View", "Guide", "Menu", "LS", "RS", "LB", "RB", "DpadUp", "DpadDown", "DpadLeft", "DpadRight" };
    return b >= 0 && b < (int)(sizeof n / sizeof *n) ? n[b] : "?";
}
static SDL_Joystick *sFake = (SDL_Joystick *)1;
Uint32 SDL_WasInit(Uint32 flags) { return flags; }
int SDL_JoystickAttachVirtualEx(const SDL_VirtualJoystickDesc *d) { return 0; }
SDL_Joystick *SDL_JoystickOpen(int i) { return sFake; }
void SDL_JoystickClose(SDL_Joystick *j) {}
int SDL_NumJoysticks(void) { return 1; }
SDL_bool SDL_JoystickIsVirtual(int i) { return SDL_TRUE; }
int SDL_JoystickDetachVirtual(int i) { return 0; }
const char *SDL_GetError(void) { return ""; }
SDL_bool SDL_SetHint(const char *n, const char *v) { return SDL_TRUE; }
int SDL_JoystickSetVirtualButton(SDL_Joystick *j, int b, Uint8 v) { printf("pad: %s %s\n", Name(b), v ? "down" : "up"); fflush(stdout); return 0; }
int SDL_JoystickSetVirtualAxis(SDL_Joystick *j, int a, Sint16 v)
{
    if (a == SDL_CONTROLLER_AXIS_TRIGGERLEFT || a == SDL_CONTROLLER_AXIS_TRIGGERRIGHT) {
        printf("pad: %s %s\n", a == SDL_CONTROLLER_AXIS_TRIGGERLEFT ? "LT" : "RT", v > 0 ? "down" : "up"); fflush(stdout);
    }
    return 0;
}
void *SDL_memset(void *dst, int c, size_t len) { return memset(dst, c, len); }
