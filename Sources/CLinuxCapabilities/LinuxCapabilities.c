#include "CLinuxCapabilities.h"

#if defined(__linux__)

#include <grp.h>
#include <linux/capability.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>

/// Whether the user of this process belongs to `AFTERTALK_CAPABILITY_GROUP`.
static bool is_group_member(void) {
    const struct group *entry = getgrnam(AFTERTALK_CAPABILITY_GROUP);
    if (entry == NULL) return false;
    const gid_t wanted = entry->gr_gid;
    if (getgid() == wanted) return true;

    const int count = getgroups(0, NULL);
    if (count <= 0) return false;
    gid_t *groups = calloc((size_t)count, sizeof(gid_t));
    if (groups == NULL) return false;
    const int filled = getgroups(count, groups);
    bool found = false;
    for (int i = 0; i < filled && !found; i++) found = groups[i] == wanted;
    free(groups);
    return found;
}

void aftertalk_apply_capability_policy(void) {
    // Version 3 has two 32-bit words per set; both capabilities are in the first one.
    struct __user_cap_header_struct header = { .version = _LINUX_CAPABILITY_VERSION_3, .pid = 0 };
    struct __user_cap_data_struct data[_LINUX_CAPABILITY_U32S_3];
    memset(data, 0, sizeof(data));
    if (syscall(SYS_capget, &header, data) != 0) return;

    const __u32 network = (1u << CAP_NET_RAW) | (1u << CAP_NET_BIND_SERVICE);
    const __u32 dormant = data[0].permitted & ~data[0].effective & network;
    if (dormant == 0) return;

    if (getuid() == 0 || is_group_member()) {
        data[0].effective |= dormant;
    } else {
        data[0].permitted &= ~dormant;
        data[0].inheritable &= ~dormant;
    }
    // The set belongs to a thread, and later threads copy it from this one.
    if (syscall(SYS_capset, &header, data) != 0 && !(data[0].effective & dormant)) {
        // Never go on with capabilities that this user may not have.
        _exit(126);
    }
}

__attribute__((constructor))
static void apply_at_start(void) {
    aftertalk_apply_capability_policy();
}

#else

void aftertalk_apply_capability_policy(void) {}

#endif
