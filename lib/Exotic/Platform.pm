use v5.40;
use experimental qw[class builtin];

package Exotic::Platform v0.0.1 {

    class Exotic::Platform {
        field $platform   : reader : param;
        field $os         : reader;
        field @hosts      : reader;
        field @archs      : reader;
        field %formats    : reader;
        field @toolchains : reader;
        field $menu       : reader : param = undef;
        #
        method set_os($val)                { $os             = $val;  $self }
        method set_hosts(@vals)            { @hosts          = @vals; $self }
        method set_archs(@vals)            { @archs          = @vals; $self }
        method set_formats( $type, $name ) { $formats{$type} = $name; $self }
        method set_toolchains(@vals)       { @toolchains     = @vals; $self }
        method set_menu($val)              { $menu           = $val;  $self }
    };

    sub linux () {
        __PACKAGE__->new( platform => 'linux' )
            ->set_os('linux')
            ->set_hosts( "macosx", "linux", "windows", "bsd" )
            ->set_archs(
            "i386",     "x86_64",  "armv7",   "armv7s", "arm64", "mips",  "mips64",  "mipsel",
            "mips64el", "loong64", "riscv64", "s390x",  "ppc",   "ppc64", "ppc64el", "sparc64"
            )
            ->set_formats( "static", "lib$(name).a" )
            ->set_formats( "object", "$(name).o" )
            ->set_formats( "shared", "lib$(name).so" )
            ->set_formats( "symbol", "$(name).sym" )
            ->set_installdir("/usr/local")->

            # The cross toolchain should be placed after the host toolchain.
            # otherwise, if the host toolchain is explicitly loaded in the target,
            # the cross toolchain will be selected incorrectly in toolchain.lua.
            #
            # TODO Perhaps we should handle it better, or remove the cross toolchain.
            set_toolchains(
            "envs", "gcc",   "clang",    "cross", "yasm", "nasm", "fasm", "cuda", "ascendc", "go",
            "rust", "swift", "gfortran", "zig",   "fpc",  "nim",  "dotnet"
            )

        #     set_menu {
        #                 config =
        #                 {
        #                     {category = "Cuda SDK Configuration"                                            }
        #                 ,   {nil, "cuda",           "kv", "auto",       "The Cuda SDK Directory"            }
        #                 ,   {nil, "cuda_sdkver",    "kv", "auto",       "The Cuda SDK Version"              }
        #                 ,   {category = "Qt SDK Configuration"                                              }
        #                 ,   {nil, "qt",             "kv", "auto",       "The Qt SDK Directory"              }
        #                 ,   {nil, "qt_host",        "kv", "auto",       "The Qt Host SDK Directory"         }
        #                 ,   {nil, "qt_sdkver",      "kv", "auto",       "The Qt SDK Version"                }
        #                 ,   {category = "Vcpkg Configuration"                                               }
        #                 ,   {nil, "vcpkg",          "kv", "auto",       "The Vcpkg Directory"               }
        #                 }
        #
        #             ,   global =
        #                 {
        #                     {category = "Cuda SDK Configuration"                                            }
        #                 ,   {nil, "cuda",           "kv", "auto",       "The Cuda SDK Directory"            }
        #                 ,   {category = "Qt SDK Configuration"                                              }
        #                 ,   {nil, "qt",             "kv", "auto",       "The Qt SDK Directory"              }
        #                 ,   {nil, "qt_host",        "kv", "auto",       "The Qt Host SDK Directory"         }
        #                 ,   {category = "Vcpkg Configuration"                                               }
        #                 ,   {nil, "vcpkg",          "kv", "auto",       "The Vcpkg Directory"               }
        #                 }
        #             }
    }

    sub macosx() {
        __PACKAGE__->new( platform => 'macosx' )
            ->set_os("macosx")
            ->set_hosts("macosx")
            ->set_archs( "x86_64", "arm64" )
            ->set_formats( "static", "lib$(name).a" )
            ->set_formats( "object", "$(name).o" )
            ->set_formats( "shared", "lib$(name).dylib" )
            ->set_formats( "symbol", "$(name).dSYM" )
            ->set_installdir("/usr/local")
            ->set_toolchains( "envs", "xcode", "clang", "gcc", "yasm", "nasm", "cuda", "rust", "go", "gfortran", "zig", "fpc", "nim", "dotnet" )

        #     set_menu {
        #                 config =
        #                 {
        #                     {category = "XCode SDK Configuration"                                                    }
        #                 ,   {nil, "xcode",                   "kv", "auto",       "The Xcode Application Directory"   }
        #                 ,   {nil, "xcode_sdkver",            "kv", "auto",       "The SDK Version for Xcode"         }
        #                 ,   {nil, "xcode_bundle_identifier", "kv", "auto",       "The Bundle Identifier for Xcode"   }
        #                 ,   {nil, "xcode_codesign_identity", "kv", "auto",       "The Codesign Identity for Xcode"   }
        #                 ,   {nil, "xcode_mobile_provision",  "kv", "auto",       "The Mobile Provision for Xcode"    }
        #                 ,   {nil, "target_minver",           "kv", "auto",       "The Target Minimal Version"        }
        #                 ,   {nil, "appledev",                "kv", nil,          "The Apple Device Type",
        #                                                                          values = {"simulator", "iphone", "watchtv", "appletv", "catalyst"}}
        #                 ,   {category = "Cuda SDK Configuration"                                                     }
        #                 ,   {nil, "cuda",                    "kv", "auto",       "The Cuda SDK Directory"            }
        #                 ,   {nil, "cuda_sdkver",             "kv", "auto",       "The Cuda SDK Version"              }
        #                 ,   {category = "Qt SDK Configuration"                                                       }
        #                 ,   {nil, "qt",                      "kv", "auto",       "The Qt SDK Directory"              }
        #                 ,   {nil, "qt_host",                 "kv", "auto",       "The Qt Host SDK Directory"         }
        #                 ,   {nil, "qt_sdkver",               "kv", "auto",       "The Qt SDK Version"                }
        #                 ,   {category = "Vcpkg Configuration"                                                        }
        #                 ,   {nil, "vcpkg",                   "kv", "auto",       "The Vcpkg Directory"               }
        #                 }
        #
        #             ,   global =
        #                 {
        #                     {category = "XCode SDK Configuration"                                                    }
        #                 ,   {nil, "xcode",                   "kv", "auto",       "The Xcode Application Directory"   }
        #                 ,   {nil, "xcode_bundle_identifier", "kv", "auto",       "The Bundle Identifier for Xcode"   }
        #                 ,   {nil, "xcode_codesign_identity", "kv", "auto",       "The Codesign Identity for Xcode"   }
        #                 ,   {nil, "xcode_mobile_provision",  "kv", "auto",       "The Mobile Provision for Xcode"    }
        #                 ,   {category = "Cuda SDK Configuration"                                                     }
        #                 ,   {nil, "cuda",                    "kv", "auto",       "The Cuda SDK Directory"            }
        #                 ,   {category = "Qt SDK Configuration"                                                       }
        #                 ,   {nil, "qt",                      "kv", "auto",       "The Qt SDK Directory"              }
        #                 ,   {nil, "qt_host",                 "kv", "auto",       "The Qt Host SDK Directory"         }
        #                 ,   {category = "Vcpkg Configuration"                                                        }
        #                 ,   {nil, "vcpkg",                   "kv", "auto",       "The Vcpkg Directory"               }
        #                 }
        #             }
    }

    sub windows() {
        __PACKAGE__->new( platform => 'windows' )
            ->set_os('windows')
            ->set_hosts("windows")
            ->set_archs( "x86", "x64", "arm", "arm64", "arm64ec" )
            ->set_formats( "static", "$(name).lib" )
            ->set_formats( "object", "$(name).obj" )
            ->set_formats( "shared", "$(name).dll" )
            ->set_formats( "binary", "$(name).exe" )
            ->set_formats( "symbol", "$(name).pdb" )
            ->set_toolchains( "msvc", "clang", "yasm", "nasm", "cuda", "rust", "swift", "go", "gfortran", "zig", "fpc", "nim", "dotnet" )
#
#     set_menu {
#                 config =
#                 {
#                     {category = "Visual Studio SDK Configuration"                                   }
#                 ,   {nil, "vs",          "kv", "auto", "The Microsoft Visual Studio"
#                                                     , "  e.g. --vs=2017"                            }
#                 ,   {nil, "vs_toolset",  "kv", nil,    "The Microsoft Visual Studio Toolset Version"
#                                                     , "  e.g. --vs_toolset=14.0"                    }
#                 ,   {nil, "vs_sdkver",   "kv", nil,    "The Windows SDK Version of Visual Studio"
#                                                     , "  e.g. --vs_sdkver=10.0.15063.0"             }
#                 ,   {nil, "vs_runtime",  "kv", nil,    "The Runtime library of Visual Studio (deprecated, please use --runtimes)"
#                                                     , values = {"MT", "MTd", "MD", "MDd"}           }
#                 ,   {category = "Cuda SDK Configuration"                                            }
#                 ,   {nil, "cuda",        "kv", "auto", "The Cuda SDK Directory"                     }
#                 ,   {nil, "cuda_sdkver", "kv", "auto", "The Cuda SDK Version"                       }
#                 ,   {category = "Qt SDK Configuration"                                              }
#                 ,   {nil, "qt",          "kv", "auto", "The Qt SDK Directory"                       }
#                 ,   {nil, "qt_host",     "kv", "auto", "The Qt Host SDK Directory"                  }
#                 ,   {nil, "qt_sdkver",   "kv", "auto", "The Qt SDK Version"                         }
#                 ,   {category = "WDK Configuration"                                                 }
#                 ,   {nil, "wdk",         "kv", "auto", "The WDK Directory"                          }
#                 ,   {nil, "wdk_sdkver",  "kv", "auto", "The WDK Version"                            }
#                 ,   {nil, "wdk_winver",  "kv", "auto", "The WDK Windows Version"
#                                                     , values = function (complete)
#                                                         if complete then
#                                                             return {"win10_rs3", "win10", "win81", "win8", "win7_sp3", "win7_sp2", "win7_sp1", "win7"}
#                                                         else
#                                                             return {"win10[|_rs3]", "win81", "win8", "win7[|_sp1|_sp2|_sp3]"}
#                                                         end
#                                                     end                                             }
#                 ,   {category = "Vcpkg Configuration"                                               }
#                 ,   {nil, "vcpkg",       "kv", "auto", "The Vcpkg Directory"                        }
#                 }
#
#             ,   global =
#                 {
#                     {category = "Visual Studio SDK Configuration"                                   }
#                 ,   {nil, "vs",          "kv", "auto", "The Microsoft Visual Studio"                }
#                 ,   {category = "Cuda SDK Configuration"                                            }
#                 ,   {nil, "cuda",        "kv", "auto", "The Cuda SDK Directory"                     }
#                 ,   {category = "Qt SDK Configuration"                                              }
#                 ,   {nil, "qt",          "kv", "auto", "The Qt SDK Directory"                       }
#                 ,   {nil, "qt_host",     "kv", "auto", "The Qt Host SDK Directory"                  }
#                 ,   {category = "WDK Configuration"                                                 }
#                 ,   {nil, "wdk",         "kv", "auto", "The WDK Directory"                          }
#                 ,   {category = "Vcpkg Configuration"                                               }
#                 ,   {nil, "vcpkg",       "kv", "auto", "The Vcpkg Directory"                        }
#                 }
#             }
    }

    sub mingw () {
        __PACKAGE__->new( platform => 'mingw' )->set_os('windows')->set_hosts( "macosx", "linux", "windows", "bsd" )->

            # set archs, arm/arm64 only for llvm-mingw
            set_archs( "i386", "x86_64", "arm", "arm64" )
            ->set_formats( "static", "lib$(name).a" )
            ->set_formats( "object", "$(name).obj" )
            ->set_formats( "shared", "lib$(name).dll" )
            ->set_formats( "binary", "$(name).exe" )
            ->set_formats( "symbol", "$(name).pdb" )
            ->set_toolchains( "envs", "mingw", "yasm", "nasm", "fasm", "go" )
        #
        #     set_menu {
        #                 config =
        #                 {
        #                     {category = "MingW Configuration"                                     }
        #                 ,   {nil, "mingw",          "kv", nil,          "The MingW SDK Directory" }
        #                 }
        #
        #             ,   global =
        #                 {
        #                     {category = "MingW Configuration"                                     }
        #                 ,   {nil, "mingw",          "kv", nil,          "The MingW SDK Directory" }
        #                 }
        #             }
    }
};
#
1;
