#include "UTMBuildIdentity.h"
#ifndef UTM_BUILDER_COMMIT
#define UTM_BUILDER_COMMIT ""
#endif
#ifndef UTM_BUILDER_CLEAN
#define UTM_BUILDER_CLEAN -1
#endif
const char *utm_builder_commit(void) { return UTM_BUILDER_COMMIT; }
int utm_builder_clean(void) { return UTM_BUILDER_CLEAN; }
