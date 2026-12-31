#ifndef AFTERTALK_LINUX_CAPABILITIES_H
#define AFTERTALK_LINUX_CAPABILITIES_H

#ifdef __cplusplus
extern "C" {
#endif

/// Group whose members may use the network capabilities that the Linux packages give the programs.
#define AFTERTALK_CAPABILITY_GROUP "aftertalk"

/// Take up or give up the file capabilities of this program. Runs by itself before `main`.
///
/// The packages install the programs with `cap_net_raw,cap_net_bind_service=p`: permitted, but not
/// effective (capabilities(7), "File capabilities"). Everyone may start the programs, but reading and
/// sending raw Ethernet frames and binding ports below 1024 are for root and members of
/// `AFTERTALK_CAPABILITY_GROUP`. For them this makes the capabilities effective; for anyone else it
/// removes them for good. Programs started as root, with ambient capabilities (systemd) or with
/// `=ep` file capabilities already have them in effect and are left alone.
void aftertalk_apply_capability_policy(void);

#ifdef __cplusplus
}
#endif

#endif
