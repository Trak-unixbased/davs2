#!/bin/sh

# ============================================================================
# File:
#   version.sh
#   - get version of repository and generate the file version.h
# Author:
#   Falei LUO <falei.luo@gmail.com>
#
# Fixes:
#   - the build number used "git rev-list --count origin/master", which fails
#     (empty VER_BUILD -> broken version.h) in forks whose default branch is
#     not "master", in shallow clones, detached CI checkouts, git worktrees
#     (.git is a file) ... HEAD is used now, with fall-backs.
#   - DAVS2_VER_BUILD / DAVS2_VER_SHA may be given by the environment (build
#     from a tarball, distribution packaging).
#   - SOURCE_DATE_EPOCH is honoured for reproducible builds.
# ============================================================================

cd "$(dirname "$0")" || exit 1

# setting API version
api=`grep '#define DAVS2_BUILD' < ./source/davs2.h | sed 's/^.* \([1-9][0-9]*\).*$/\1/'`
VER_R=0
VER_SHA='not-in-git-tree'

# get version of local HEAD
if command -v git >/dev/null 2>&1 && git rev-parse --git-dir >/dev/null 2>&1 ; then
    VER_R=`git rev-list --count HEAD 2>/dev/null`
    VER_SHA=`git rev-parse HEAD 2>/dev/null | cut -c -16`
fi
[ -n "$DAVS2_VER_BUILD" ] && VER_R="$DAVS2_VER_BUILD"
[ -n "$DAVS2_VER_SHA" ]   && VER_SHA="$DAVS2_VER_SHA"
case "$VER_R" in
    ''|*[!0-9]*) VER_R=0 ;;
esac
[ -n "$VER_SHA" ] || VER_SHA='not-in-git-tree'

# generate version numbers
VER_MAJOR=`echo $(($api / 10))`
VER_MINOR=`echo $(($api % 10))`

# date and time information (reproducible when SOURCE_DATE_EPOCH is set)
if [ -n "$SOURCE_DATE_EPOCH" ]; then
    BUILD_TIME=`LC_ALL=C date -u -d "@$SOURCE_DATE_EPOCH" "+%Y-%m-%d %H:%M:%S" 2>/dev/null || LC_ALL=C date -u -r "$SOURCE_DATE_EPOCH" "+%Y-%m-%d %H:%M:%S"`
else
    BUILD_TIME=`date "+%Y-%m-%d %H:%M:%S"`
fi

# generate the file version.h
echo "// ==========================================================================="  > version.h
echo "// version.h"                                                                   >> version.h
echo "// - collection of version numbers"                                             >> version.h
echo "//"                                                                             >> version.h
echo "// Author:  Falei LUO <falei.luo@gmail.com>"                                    >> version.h
echo "//"                                                                             >> version.h
echo "// ===========================================================================" >> version.h
echo ""                                                                               >> version.h
echo "#ifndef DAVS2_VERSION_H"                                                        >> version.h
echo "#define DAVS2_VERSION_H"                                                        >> version.h
echo ""                                                                               >> version.h
echo "// version number"                                                              >> version.h
echo "#define VER_MAJOR         $VER_MAJOR     // major version number"               >> version.h
echo "#define VER_MINOR         $VER_MINOR     // minor version number"               >> version.h
echo "#define VER_BUILD         $VER_R    // build number"                            >> version.h
echo "#define VER_SHA_STR       \"$VER_SHA\"  // commit id"                           >> version.h
echo ""                                                                               >> version.h
echo "// stringify"                                                                   >> version.h
echo "#define _TOSTR(x)       #x            // stringify x"                           >> version.h
echo "#define TOSTR(x)        _TOSTR(x)     // stringify x, perform macro expansion"  >> version.h
echo ""                                                                               >> version.h
echo "// define XVERSION string"                                                      >> version.h
echo "#define XVERSION        VER_MAJOR, VER_MINOR, VER_BUILD"                        >> version.h
echo "#define XVERSION_STR    TOSTR(VER_MAJOR) \".\" TOSTR(VER_MINOR) \".\" TOSTR(VER_BUILD) \" \" VER_SHA_STR" >> version.h
echo "#define XBUILD_TIME     \"$BUILD_TIME\""                                        >> version.h
echo ""                                                                               >> version.h
echo "#endif // DAVS2_VERSION_H"                                                      >> version.h

mv version.h source/version.h

# show version informations
echo "#define DAVS2_BUILD      $api"
echo "#define DAVS2_POINTVER \"$VER_MAJOR.$VER_MINOR.$VER_R\""
