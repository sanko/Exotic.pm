#define PERL_NO_GET_CONTEXT
#include "EXTERN.h"
#include "perl.h"
#include "XSUB.h"

#include <zlib.h>

MODULE = Exotic::Demo::Zlib    PACKAGE = Exotic::Demo::Zlib

const char *
zlib_version()
    CODE:
        RETVAL = zlibVersion();
    OUTPUT:
        RETVAL
