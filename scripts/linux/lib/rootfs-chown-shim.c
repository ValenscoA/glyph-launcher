/* Rootfs-only chown shim for SigilNest's unprivileged bwrap test harness.
 *
 * The harness maps a single uid/gid (0) into a disposable user namespace, so
 * package postinst scripts that chown files to named system users/groups
 * (messagebus, adm, ...) fail with EINVAL. This shim makes chown-family calls
 * succeed inside the disposable rootfs; files remain owned by the namespace
 * root (host uid 1000), which is the correct root:root view for the package
 * tree. It is only preloaded for fake-root (uid 0) rootfs runs and never on
 * the host or for unprivileged uid 1000 application runs.
 */
#define _GNU_SOURCE
#include <sys/types.h>
#include <unistd.h>

int chown(const char *path, uid_t owner, gid_t group) {
    (void)path;
    (void)owner;
    (void)group;
    return 0;
}

int lchown(const char *path, uid_t owner, gid_t group) {
    (void)path;
    (void)owner;
    (void)group;
    return 0;
}

int fchown(int fd, uid_t owner, gid_t group) {
    (void)fd;
    (void)owner;
    (void)group;
    return 0;
}

int fchownat(int dirfd, const char *path, uid_t owner, gid_t group, int flags) {
    (void)dirfd;
    (void)path;
    (void)owner;
    (void)group;
    (void)flags;
    return 0;
}
