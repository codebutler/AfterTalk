/**
 * JavaScript bindings for libsmb2 WASM module
 *
 * This file provides a simplified API for using libsmb2 from JavaScript.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <time.h>

#include <emscripten.h>

#include <smb2/smb2.h>
#include <smb2/libsmb2.h>

// Export functions for JavaScript
EMSCRIPTEN_KEEPALIVE
struct smb2_context* smb2_js_init(void) {
    return smb2_init_context();
}

EMSCRIPTEN_KEEPALIVE
void smb2_js_destroy(struct smb2_context *smb2) {
    if (smb2) {
        smb2_destroy_context(smb2);
    }
}

EMSCRIPTEN_KEEPALIVE
void smb2_js_set_user(struct smb2_context *smb2, const char *user) {
    if (smb2 && user) {
        smb2_set_user(smb2, user);
    }
}

EMSCRIPTEN_KEEPALIVE
void smb2_js_set_password(struct smb2_context *smb2, const char *password) {
    if (smb2 && password) {
        smb2_set_password(smb2, password);
    }
}

EMSCRIPTEN_KEEPALIVE
void smb2_js_set_domain(struct smb2_context *smb2, const char *domain) {
    if (smb2 && domain) {
        smb2_set_domain(smb2, domain);
    }
}

EMSCRIPTEN_KEEPALIVE
void smb2_js_set_workstation(struct smb2_context *smb2, const char *workstation) {
    if (smb2 && workstation) {
        smb2_set_workstation(smb2, workstation);
    }
}

EMSCRIPTEN_KEEPALIVE
void smb2_js_set_security_mode(struct smb2_context *smb2, int mode) {
    if (smb2) {
        smb2_set_security_mode(smb2, (uint16_t)mode);
    }
}

EMSCRIPTEN_KEEPALIVE
void smb2_js_set_seal(struct smb2_context *smb2, int val) {
    if (smb2) {
        smb2_set_seal(smb2, val);
    }
}

EMSCRIPTEN_KEEPALIVE
void smb2_js_set_sign(struct smb2_context *smb2, int val) {
    if (smb2) {
        smb2_set_sign(smb2, val);
    }
}

EMSCRIPTEN_KEEPALIVE
void smb2_js_set_timeout(struct smb2_context *smb2, int seconds) {
    if (smb2) {
        smb2_set_timeout(smb2, seconds);
    }
}

EMSCRIPTEN_KEEPALIVE
const char* smb2_js_get_error(struct smb2_context *smb2) {
    if (smb2) {
        return smb2_get_error(smb2);
    }
    return "No context";
}

EMSCRIPTEN_KEEPALIVE
int smb2_js_get_fd(struct smb2_context *smb2) {
    if (smb2) {
        return smb2_get_fd(smb2);
    }
    return -1;
}

EMSCRIPTEN_KEEPALIVE
int smb2_js_which_events(struct smb2_context *smb2) {
    if (smb2) {
        return smb2_which_events(smb2);
    }
    return 0;
}

// Version info
EMSCRIPTEN_KEEPALIVE
const char* smb2_js_version(void) {
    return "libsmb2 WASM 6.1.0";
}

// Return SMB2 protocol constants
EMSCRIPTEN_KEEPALIVE
int smb2_js_const_signing_enabled(void) {
    return SMB2_NEGOTIATE_SIGNING_ENABLED;
}

EMSCRIPTEN_KEEPALIVE
int smb2_js_const_signing_required(void) {
    return SMB2_NEGOTIATE_SIGNING_REQUIRED;
}
