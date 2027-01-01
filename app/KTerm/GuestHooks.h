#ifndef KTERM_GUEST_HOOKS_H
#define KTERM_GUEST_HOOKS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Install guest bundle, executable path, environment, and defaults isolation hooks.
// Returns 0 on success, or writes an error message and returns 1.
int kterm_guest_hooks_activate(const char *executablePath,
                               const char *bundlePath,
                               const char *bundleIdentifier,
                               const char *containerPath,
                               char *errorMessage,
                               size_t errorMessageLen);

void kterm_guest_hooks_deactivate(void);

// Patch UIApplicationMain in the guest executable image, call its main function
// to capture the UIApplicationDelegate class, and return the class name.
int kterm_guest_capture_delegate(const void *imageHeader,
                                 int (*guestMain)(int, char **),
                                 const char *executablePath,
                                 char *delegateName,
                                 size_t delegateNameLen,
                                 char *errorMessage,
                                 size_t errorMessageLen);

// Run the guest's UIKit application lifecycle manually against KTerm's UIApplication.
int kterm_guest_ui_start(const char *delegateName,
                         char *errorMessage,
                         size_t errorMessageLen);

void kterm_guest_ui_stop(void);

// Store KTerm's scene connection options so guest scene delegates can be connected.
void kterm_guest_store_scene_options(const void *options);

// Forward a UISceneDelegate lifecycle callback to the guest scene delegate.
void kterm_guest_scene_forward(int event);

#ifdef __cplusplus
}
#endif

#endif
