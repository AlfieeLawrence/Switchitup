// SwitchitupCodeSigner.h: Native iOS Security.framework Mach-O dylib signer for Switchitup.
// Stores user-provided .p12 certificate, password, and optional .mobileprovision securely in the
// iOS Keychain, and atomically signs only the small local code/game.dylib for FlekDeck/LiveContainer.
#pragma once
#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Import a user-provided .p12/.pfx certificate with password into the iOS Keychain.
// Returns 1 on success (writing a human-readable summary to summary_out), 0 on failure.
int sw_signer_import_p12(const char *p12_path,
                         const char *password,
                         char *summary_out,
                         size_t summary_cap,
                         char *err_out,
                         size_t err_cap);

// Import an optional .mobileprovision file into the iOS Keychain (extracts Team ID if needed).
int sw_signer_import_provision(const char *prov_path,
                               char *summary_out,
                               size_t summary_cap,
                               char *err_out,
                               size_t err_cap);

// Remove all stored signing credentials from the iOS Keychain and clear signed-state markers.
void sw_signer_clear_credentials(void);

// Returns true if a signing certificate is currently stored in the iOS Keychain.
bool sw_signer_has_certificate(void);

// Writes a short non-secret summary (CN + Team ID) of the stored certificate into out.
void sw_signer_cert_summary(char *out, size_t cap);

// If the stored certificate's Team ID differs from Switchitup's own bundle Team ID,
// writes a warning message into out and returns true; otherwise returns false.
bool sw_signer_team_mismatch_warning(char *out, size_t cap);

// Returns true if dylib_path has already been signed by the current certificate and hasn't changed since.
bool sw_signer_is_signed_for_current_cert(const char *dylib_path, const char *title_id);

// Atomically signs the ARM64 Mach-O dylib at dylib_path using the Keychain-stored certificate.
// Original dylib is preserved untouched if signing fails.
// Returns 1 on success, 0 on failure (reason in err_out).
int sw_signer_sign_dylib(const char *dylib_path,
                         const char *title_id,
                         char *err_out,
                         size_t err_cap);

#ifdef __cplusplus
}
#endif
