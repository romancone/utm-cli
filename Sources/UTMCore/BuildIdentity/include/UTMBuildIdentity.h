// The identity of this build of utm-cli, fixed when the package was built. Package.swift fills in the values
// from the checkout it was built in; a build outside a Git checkout has an empty commit.
#ifndef UTM_BUILD_IDENTITY_H
#define UTM_BUILD_IDENTITY_H
const char *utm_builder_commit(void);
// 1: the checkout had no uncommitted change; 0: it had; -1: not known.
int utm_builder_clean(void);
#endif
