#!/usr/bin/env bash
set -euo pipefail
MODE="${1:-sim-x86_64}" # sim-x86_64 | sim-arm64 | device | all
TOOLCHAIN_ROOT="$HOME/.local/legado-toolchain"
export PATH="$TOOLCHAIN_ROOT/tools/bin:$PATH"
JDK26_HOME="$TOOLCHAIN_ROOT/jdk26/Contents/Home"

MOBILE_SRC="$TOOLCHAIN_ROOT/src/openjdk-mobile"
LIBFFI_OUT="$TOOLCHAIN_ROOT/libffi-ios"
CUPS_INC="$(xcrun --sdk macosx --show-sdk-path)/usr/include"
NCPU="$(sysctl -n hw.ncpu)"

if [ ! -d "$MOBILE_SRC" ]; then
  echo "ERROR: $MOBILE_SRC not found. Run OpenJdkMobile/scripts/setup_toolchain.sh first." >&2
  exit 1
fi

# Fix iOS crash: openjdk/mobile bsd_zero ucontext helpers are
# ShouldNotCallThis(), but JVM_handle_bsd_signal -> ucontext_get_pc is
# reached during JNI_CreateJavaVM on Apple platforms. Patch them in the
# checked-out mobile source before building (idempotent).
BSD_ZERO_CPP="$MOBILE_SRC/src/hotspot/os_cpu/bsd_zero/os_bsd_zero.cpp"
if grep -q 'Leaflow: Apple ucontext' "$BSD_ZERO_CPP"; then
  echo "bsd_zero ucontext patch already applied, skipping."
else
  python3 - "$BSD_ZERO_CPP" <<'PYEOF'
import re, sys
path = sys.argv[1]
with open(path) as f:
    src = f.read()
repls = [
    ("ucontext_get_pc",
     r"address os::Posix::ucontext_get_pc\(const ucontext_t\* uc\) \{\s*ShouldNotCallThis\(\);\s*return nullptr;\s*\}",
     '''address os::Posix::ucontext_get_pc(const ucontext_t* uc) {
  // Leaflow: Apple ucontext implementation (was ShouldNotCallThis)
#if defined(__APPLE__) && defined(__aarch64__)
  return (address)uc->uc_mcontext->__ss.__pc;
#elif defined(__APPLE__) && defined(__x86_64__)
  return (address)uc->uc_mcontext->__ss.__rip;
#else
  return nullptr;
#endif
}'''),
    ("ucontext_set_pc",
     r"void os::Posix::ucontext_set_pc\(ucontext_t \* uc, address pc\) \{\s*ShouldNotCallThis\(\);\s*\}",
     '''void os::Posix::ucontext_set_pc(ucontext_t * uc, address pc) {
  // Leaflow: Apple ucontext implementation (was ShouldNotCallThis)
#if defined(__APPLE__) && defined(__aarch64__)
  uc->uc_mcontext->__ss.__pc = (uint64_t)pc;
#elif defined(__APPLE__) && defined(__x86_64__)
  uc->uc_mcontext->__ss.__rip = (uint64_t)pc;
#else
  (void)uc;
  (void)pc;
#endif
}'''),
    ("fetch_frame_from_context(const void* ucVoid,",
     r"address os::fetch_frame_from_context\(const void\* ucVoid,\s*intptr_t\*\* ret_sp,\s*intptr_t\*\* ret_fp\) \{\s*ShouldNotCallThis\(\);\s*return nullptr;\s*\}",
     '''address os::fetch_frame_from_context(const void* ucVoid,
                                     intptr_t** ret_sp,
                                     intptr_t** ret_fp) {
  // Leaflow: Apple ucontext implementation (was ShouldNotCallThis);
  // return type is address in this tree (cf. bsd_aarch64), not ExtendedPC.
  const ucontext_t* uc = (const ucontext_t*)ucVoid;
#if defined(__APPLE__) && defined(__aarch64__)
  *ret_sp = (intptr_t*)uc->uc_mcontext->__ss.__sp;
  *ret_fp = (intptr_t*)uc->uc_mcontext->__ss.__fp;
  return (address)uc->uc_mcontext->__ss.__pc;
#elif defined(__APPLE__) && defined(__x86_64__)
  *ret_sp = (intptr_t*)uc->uc_mcontext->__ss.__rsp;
  *ret_fp = (intptr_t*)uc->uc_mcontext->__ss.__rbp;
  return (address)uc->uc_mcontext->__ss.__rip;
#else
  (void)uc;
  *ret_sp = nullptr;
  *ret_fp = nullptr;
  return nullptr;
#endif
}'''),
    ("frame os::fetch_frame_from_context(const void* ucVoid)",
     r"frame os::fetch_frame_from_context\(const void\* ucVoid\) \{\s*ShouldNotCallThis\(\);\s*return frame\(\);\s*\}",
     '''frame os::fetch_frame_from_context(const void* ucVoid) {
  // Leaflow: Apple ucontext implementation (was ShouldNotCallThis);
  // Zero frame has no (sp, fp, pc) ctor (cf. linux_zero dummy frame).
  intptr_t* sp = nullptr;
  intptr_t* fp = nullptr;
  address epc = os::fetch_frame_from_context(ucVoid, &sp, &fp);
  (void)fp;
  if (epc == nullptr || sp == nullptr) {
    return frame();
  }
  frame dummy = frame();
  dummy.set_sp(sp);
  dummy.set_pc(epc);
  return dummy;
}'''),
    ("fetch_bcp_from_context",
     r"(?:address|intptr_t\*)\s+os::fetch_bcp_from_context\s*\(const void\*\s+ucVoid\)\s*\{\s*ShouldNotCallThis\(\);\s*return nullptr;\s*\}",
     '''intptr_t* os::fetch_bcp_from_context(const void* ucVoid) {
  // Leaflow: Apple ucontext implementation (was ShouldNotCallThis)
  (void)ucVoid;
  return nullptr;
}'''),
]
for name, pattern, new in repls:
    src, n = re.subn(pattern, lambda m: new, src, count=1)
    if n != 1:
        print(f"ERROR: expected original for {name} not found in {path}", file=sys.stderr)
        idx = src.find(name)
        print("--- context ---" if idx >= 0 else "--- name not found, file head ---", file=sys.stderr)
        print(src[max(0, idx - 200):idx + 600] if idx >= 0 else src[:1000], file=sys.stderr)
        sys.exit(1)
with open(path, "w") as f:
    f.write(src)
print(f"patched {path}")
PYEOF
fi
if grep -A5 -E 'ucontext_get_pc|ucontext_set_pc|fetch_frame_from_context|fetch_bcp_from_context' "$BSD_ZERO_CPP" | grep -q '^[[:space:]]*ShouldNotCallThis'; then
  echo "ERROR: ShouldNotCallThis still present in bsd_zero ucontext helpers" >&2
  exit 1
fi
echo "bsd_zero ucontext patch applied and verified: $BSD_ZERO_CPP"

# VMError::report after JVM_handle_bsd_signal calls os::print_context and
# os::print_register_info, which are also ShouldNotCallThis() stubs in
# bsd_zero, so the error report itself recursed into a fatal crash. Replace
# both with no-ops (print_register_info still reports the pc). Separate
# marker so a checkout that already has the ucontext patch above still
# gets this one applied.
if grep -q 'Leaflow: print_context no-op' "$BSD_ZERO_CPP"; then
  echo "bsd_zero print_context patch already applied, skipping."
else
  python3 - "$BSD_ZERO_CPP" <<'PYEOF'
import re, sys
path = sys.argv[1]
with open(path) as f:
    src = f.read()
repls = [
    ("print_context",
     r"void os::print_context\s*\(outputStream\s*\*\s*st,\s*const void\s*\*\s*context\)\s*\{\s*ShouldNotCallThis\(\);\s*\}",
     '''void os::print_context(outputStream* st, const void* context) {
  // Leaflow: print_context no-op (was a fatal stub); VMError::report calls
  // this after a fatal signal and must not recurse into another crash.
  (void)context;
  if (st != nullptr) {
    st->print_cr("Registers: (not available on bsd_zero)");
  }
}'''),
    ("print_register_info",
     r"void os::print_register_info\s*\(outputStream\s*\*\s*st,\s*const void\s*\*\s*context,\s*int&\s*continuation\)\s*\{\s*ShouldNotCallThis\(\);\s*\}",
     '''void os::print_register_info(outputStream *st, const void *context, int& continuation) {
  // Leaflow: print_register_info no-op (was a fatal stub).
  (void)continuation;
  if (st != nullptr && context != nullptr) {
    st->print_cr("pc=%p", (void*)os::Posix::ucontext_get_pc((const ucontext_t*)context));
  }
}'''),
]
for name, pattern, new in repls:
    src, n = re.subn(pattern, lambda m, r=new: r, src, count=1)
    if n != 1:
        print(f"ERROR: expected original for {name} not found in {path}", file=sys.stderr)
        idx = src.find(name)
        print("--- context ---" if idx >= 0 else "--- name not found, file head ---", file=sys.stderr)
        print(src[max(0, idx - 200):idx + 600] if idx >= 0 else src[:1000], file=sys.stderr)
        sys.exit(1)
with open(path, "w") as f:
    f.write(src)
print(f"patched {path}")
PYEOF
fi
if grep -A5 -E 'os::print_context|os::print_register_info' "$BSD_ZERO_CPP" | grep -q 'ShouldNotCallThis'; then
  echo "ERROR: ShouldNotCallThis still present in bsd_zero print_context/print_register_info" >&2
  exit 1
fi
grep -q 'Leaflow: print_context no-op' "$BSD_ZERO_CPP" || { echo "ERROR: print_context patch missing after patch" >&2; exit 1; }
grep -q 'Leaflow: print_register_info no-op' "$BSD_ZERO_CPP" || { echo "ERROR: print_register_info patch missing after patch" >&2; exit 1; }
echo "bsd_zero print_context patch applied and verified: $BSD_ZERO_CPP"

# Crash-report audit v2 (build #19: VMError::report -> os::print_tos_pc
# recursed after print_context/print_register_info were no-oped).
# Audited every ShouldNotCallThis() in os_bsd_zero.cpp:
#   os::get_sender_for_C_frame(frame*), os::Posix::ucontext_get_pc,
#   os::Posix::ucontext_set_pc, os::fetch_frame_from_context (both
#   overloads), os::fetch_bcp_from_context,
#   os::pd_hotspot_signal_handler (yellow/red/unsafe branches +
#   2 commented-out), os::print_context, os::print_register_info.
# The ucontext/fetch_*/print_* ones are patched above; the remaining
# get_sender_for_C_frame and pd_hotspot_signal_handler stubs are made
# safe here (fall through to return frame() / return false), so no
# ShouldNotCallThis(); is left in the file. os::print_tos_pc is not in
# os_bsd_zero.cpp: it is defined in share/runtime/os.cpp and walks the
# stack, so it is no-oped there instead.
OS_CPP="$MOBILE_SRC/src/hotspot/share/runtime/os.cpp"
if grep -q 'Leaflow: crash-report audit v2' "$BSD_ZERO_CPP" && grep -q 'Leaflow: print_tos_pc no-op' "$OS_CPP"; then
  echo "crash-report audit v2 patch already applied, skipping."
else
  python3 - "$BSD_ZERO_CPP" "$OS_CPP" <<'PYEOF'
import re, sys
bsd_path, os_path = sys.argv[1], sys.argv[2]
with open(bsd_path) as f:
    bsd = f.read()
with open(os_path) as f:
    osc = f.read()
for sig in ["frame os::get_sender_for_C_frame(frame* fr)",
            "os::Posix::ucontext_get_pc", "os::Posix::ucontext_set_pc",
            "os::fetch_frame_from_context", "os::fetch_bcp_from_context",
            "bool PosixSignals::pd_hotspot_signal_handler",
            "void os::print_context", "void os::print_register_info"]:
    if sig not in bsd:
        print(f"ERROR: audited signature {sig!r} not found in {bsd_path}", file=sys.stderr)
        sys.exit(1)
count = bsd.count("ShouldNotCallThis();")
if "Leaflow: crash-report audit v2" in bsd and count == 0:
    print("bsd_zero part already applied")
elif count == 5:
    commented = chr(10).join(["/*if (thread->thread_state() == _thread_in_Java) {", "      ShouldNotCallThis();", "    }", "    else*/"]); assert bsd.count(commented) == 1, f"ERROR: commented-out ShouldNotCallThis block not found exactly once in {bsd_path}"; bsd = bsd.replace(commented, chr(10).join(["/*if (thread->thread_state() == _thread_in_Java) {", "      Leaflow: commented-out stub removed", "    }", "    else*/"])); bsd = bsd.replace("ShouldNotCallThis();",
        "/* Leaflow: crash-report audit v2: safe no-op, fall through to the safe return below */")
else:
    print(f"ERROR: expected 5 remaining ShouldNotCallThis(); in {bsd_path} "
          f"(get_sender_for_C_frame + pd_hotspot_signal_handler), found {count}", file=sys.stderr)
    sys.exit(1)
if "ShouldNotCallThis();" in bsd:
    print(f"ERROR: ShouldNotCallThis(); still present in {bsd_path}", file=sys.stderr)
    sys.exit(1)
if "Leaflow: print_tos_pc no-op" in osc:
    print("os.cpp part already applied")
else:
    osc, n = re.subn(r"(void os::print_tos_pc\s*\(outputStream\s*\*\s*st,\s*const void\s*\*\s*context\)\s*\{)",
        lambda m: m.group(1) + "\n  // Leaflow: print_tos_pc no-op; VMError::report calls this after a"
        "\n  // fatal signal and walking the stack here recursed into crash_handler."
        "\n  (void)st; (void)context; return;", osc, count=1)
    if n != 1:
        idx = osc.find("print_tos_pc")
        print(f"ERROR: expected original for print_tos_pc not found in {os_path}", file=sys.stderr)
        print(osc[max(0, idx - 200):idx + 600] if idx >= 0 else osc[:1000], file=sys.stderr)
        sys.exit(1)
with open(bsd_path, "w") as f:
    f.write(bsd)
with open(os_path, "w") as f:
    f.write(osc)
print(f"patched {bsd_path} and {os_path}")
PYEOF
fi
if grep -q 'ShouldNotCallThis();' "$BSD_ZERO_CPP"; then
  echo "ERROR: ShouldNotCallThis(); still present in os_bsd_zero.cpp" >&2
  exit 1
fi
grep -q 'Leaflow: crash-report audit v2' "$BSD_ZERO_CPP" || { echo "ERROR: crash-report audit v2 patch missing in $BSD_ZERO_CPP" >&2; exit 1; }
grep -q 'Leaflow: print_tos_pc no-op' "$OS_CPP" || { echo "ERROR: print_tos_pc patch missing in $OS_CPP" >&2; exit 1; }
echo "crash-report audit v2 patch applied and verified: $BSD_ZERO_CPP, $OS_CPP"

# Fix #22 crash (JNI_CreateJavaVM -> initialize_java_lang_classes ->
# NativeLookup::lookup -> ZeroInterpreter::main_loop, bad address):
# the static JDK is linked into LegadoCoreEngine.framework, NOT the main
# app executable. Upstream getProcessHandle() returns
# dlopen(NULL, RTLD_FIRST) / ::dlopen(nullptr, RTLD_FIRST), which on Darwin searches ONLY the
# main executable, so dlsym for JNI_OnLoad_java / JNI_OnLoad_zip / ...
# (NativeLibraries.c findBuiltinLib) fails, native methods of java.lang
# classes never register, and the interpreter calls a null/garbage entry.
# RTLD_DEFAULT searches every loaded image, including our framework.
JNI_UTIL_MD="$MOBILE_SRC/src/java.base/unix/native/libjava/jni_util_md.c"
OS_POSIX_CPP="$MOBILE_SRC/src/hotspot/os/posix/os_posix.cpp"
python3 - "$JNI_UTIL_MD" "$OS_POSIX_CPP" <<'PYEOF'
import sys
for path, old in [(sys.argv[1], 'dlopen(NULL, RTLD_FIRST)'), (sys.argv[2], '::dlopen(nullptr, RTLD_FIRST)')]:
    with open(path) as f:
        src = f.read()
    if 'Leaflow: RTLD_DEFAULT' in src:
        print('RTLD_DEFAULT patch already applied: ' + path)
        continue
 
    count = src.count(old)
    if count != 1:
        print('ERROR: expected exactly 1 occurrence of ' + repr(old) + ' in ' + path + ', found ' + str(count), file=sys.stderr)
        sys.exit(1)
    new = 'RTLD_DEFAULT /* Leaflow: RTLD_DEFAULT - static JDK lives in LegadoCoreEngine.framework, not the main executable */'
    with open(path, 'w') as f:
        f.write(src.replace(old, new))
    print('Patched static native lookup to RTLD_DEFAULT: ' + path)
PYEOF
grep -q 'Leaflow: RTLD_DEFAULT' "$JNI_UTIL_MD" || { echo "ERROR: RTLD_DEFAULT patch missing in $JNI_UTIL_MD" >&2; exit 1; }
grep -q 'Leaflow: RTLD_DEFAULT' "$OS_POSIX_CPP" || { echo "ERROR: RTLD_DEFAULT patch missing in $OS_POSIX_CPP" >&2; exit 1; }
echo ">>> RTLD_DEFAULT static-lookup patch verified in jni_util_md.c and os_posix.cpp"

build_slice() {
  local conf_name="$1"
  local target_triple="$2"
  local sdk_name="$3"
  local ffi_dir="$4"
  local extra_flags="$5"
  local cpp_arch="$6"

  local sdk_path
  sdk_path="$(xcrun --sdk "$sdk_name" --show-sdk-path)"

  echo "============================================================"
  echo ">>> Configuring OpenJDK Mobile: $conf_name ($target_triple)"
  echo "============================================================"
  (
    cd "$MOBILE_SRC"
    if [ ! -f "build/$conf_name/spec.gmk" ]; then
      local -a cfg_args=(
        --with-conf-name="$conf_name"
        --with-boot-jdk="$JDK26_HOME"
        --with-jobs="$NCPU"
        --disable-warnings-as-errors
        --enable-headless-only
        --openjdk-target="$target_triple"
        --with-jvm-variants=zero
        --with-sysroot="$sdk_path"
        --with-libffi-include="$ffi_dir/include"
        --with-libffi-lib="$ffi_dir"
        --with-cups-include="$CUPS_INC"
      )
      if [ -n "$extra_flags" ]; then
        cfg_args+=(
          --with-extra-cflags="$extra_flags"
          --with-extra-cxxflags="$extra_flags"
          --with-extra-ldflags="$extra_flags"
        )
      fi
      if [ -n "$cpp_arch" ]; then
        CPP="/usr/bin/clang -arch $cpp_arch -E" CXXCPP="/usr/bin/clang++ -arch $cpp_arch -E" \
          bash configure "${cfg_args[@]}"
      else
        bash configure "${cfg_args[@]}"
      fi
    else
      echo ">>> Reusing existing configure: build/$conf_name/spec.gmk"
    fi
    echo ">>> Building static-libs-image for $conf_name..."
    make CONF="$conf_name" JOBS="$NCPU" static-libs-image
    make CONF="$conf_name" JOBS="$NCPU" java.base-java java.logging-java java.xml-java java.naming-java java.sql-java java.prefs-java java.security.sasl-java java.transaction.xa-java jdk.crypto.ec-java jdk.charsets-java jdk.localedata-java jdk.unsupported-java jdk.net-java
  )
  echo ">>> Static libs produced for $conf_name:"
  ls -lh "$MOBILE_SRC/build/$conf_name/images/static-libs/lib/"*.a "$MOBILE_SRC/build/$conf_name/images/static-libs/lib/zero/libjvm.a"
}

case "$MODE" in
  sim-x86_64)
    build_slice \
      "iossim-x86_64-zero-release" \
      "x86_64-macos-ios" \
      "iphonesimulator" \
      "$LIBFFI_OUT/simulator-x86_64" \
      "-target x86_64-apple-ios16.0-simulator -mios-simulator-version-min=16.0" \
      "x86_64"
    ;;
  sim-arm64)
    build_slice \
      "iossim-arm64-zero-release" \
      "aarch64-macos-ios" \
      "iphonesimulator" \
      "$LIBFFI_OUT/simulator-arm64" \
      "-target arm64-apple-ios16.0-simulator -mios-simulator-version-min=16.0" \
      "arm64"
    ;;
  device)
    build_slice \
      "ios-aarch64-zero-release" \
      "aarch64-macos-ios" \
      "iphoneos" \
      "$LIBFFI_OUT/device" \
      "-target arm64-apple-ios16.0 -mios-version-min=16.0" \
      "arm64"
    ;;
  all)
    "$0" sim-x86_64
    "$0" device
    ;;
  *)
    echo "Usage: $0 [sim-x86_64|sim-arm64|device|all]" >&2
    exit 1
    ;;
esac
