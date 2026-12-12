#!/usr/bin/env bash
set -euo pipefail

# Build Format 3-only Windows x64 eff.dll natively on Linux using clang-cl + lld-link + xwin.
# Mirrors build.bat flags (/MT static CRT, C++17, ACL, MinHook, ImGui, Lua).

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

XWIN_DIR="${XWIN_DIR:-$HOME/.cache/xwin}"
OUT_DIR="bin/resource-directory-entry-format3"
IMGUI_DIR="bin/imgui-static"
LUA_DIR="$IMGUI_DIR/lua"

for tool in clang-cl lld-link llvm-rc llvm-lib python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "[ERROR] Required tool not found in PATH: $tool" >&2
    echo "        On Arch Linux: sudo pacman -S --needed clang lld llvm" >&2
    exit 1
  fi
done

if [ ! -d "$XWIN_DIR/crt/include" ] || [ ! -d "$XWIN_DIR/sdk/include/um" ]; then
  echo "[ERROR] MSVC/Windows SDK sysroot not found at: $XWIN_DIR" >&2
  echo "        Run: xwin --accept-license splat --output \"$XWIN_DIR\"" >&2
  exit 1
fi

COMMON_CL_FLAGS=(
  --target=x86_64-pc-windows-msvc
  /nologo
  /utf-8
  /O2
  /Oi
  /Gy
  /Gw
  /Zi
  /MT
  /EHsc
  /std:c++17
  /bigobj
  -Wno-nonportable-include-path
  -Wno-ignored-pragmas
  /imsvc "$XWIN_DIR/crt/include"
  /imsvc "$XWIN_DIR/sdk/include/ucrt"
  /imsvc "$XWIN_DIR/sdk/include/um"
  /imsvc "$XWIN_DIR/sdk/include/shared"
  /imsvc "$XWIN_DIR/sdk/include/winrt"
)

LINK_LIBPATHS=(
  "/libpath:$XWIN_DIR/crt/lib/x86_64"
  "/libpath:$XWIN_DIR/sdk/lib/ucrt/x86_64"
  "/libpath:$XWIN_DIR/sdk/lib/um/x86_64"
)

mkdir -p "$OUT_DIR" "$IMGUI_DIR" "$LUA_DIR"

# 1. Build ImGui static library (incremental)
IMGUI_SOURCES=(
  deps/imgui/imgui.cpp
  deps/imgui/imgui_draw.cpp
  deps/imgui/imgui_widgets.cpp
  deps/imgui/imgui_tables.cpp
  deps/imgui/imgui_impl_win32.cpp
  deps/imgui/imgui_impl_dx11.cpp
)
IMGUI_OBJS=()
NEED_IMGUI=0
if [ ! -f "$IMGUI_DIR/eiem_imgui.lib" ]; then
  NEED_IMGUI=1
else
  for src in "${IMGUI_SOURCES[@]}"; do
    if [ "$src" -nt "$IMGUI_DIR/eiem_imgui.lib" ]; then
      NEED_IMGUI=1
      break
    fi
  done
fi

if [ "$NEED_IMGUI" -eq 1 ]; then
  echo "[1/5] Building static ImGui library ..."
  for src in "${IMGUI_SOURCES[@]}"; do
    base="$(basename "$src" .cpp)"
    obj="$IMGUI_DIR/${base}.obj"
    IMGUI_OBJS+=("$obj")
    clang-cl "${COMMON_CL_FLAGS[@]}" /c "$src" "/Fo$obj"
  done
  llvm-lib /nologo "/out:$IMGUI_DIR/eiem_imgui.lib" "${IMGUI_OBJS[@]}"
else
  echo "[1/5] Static ImGui library up to date."
fi

# 2. Build Lua static library as C++ (incremental; matches build_imgui.cmd /TP)
LUA_OBJS=()
NEED_LUA=0
if [ ! -f "$IMGUI_DIR/eiem_lua.lib" ]; then
  NEED_LUA=1
else
  for src in deps/lua/*.c; do
    base="$(basename "$src")"
    [ "$base" = "lua.c" ] || [ "$base" = "luac.c" ] && continue
    if [ "$src" -nt "$IMGUI_DIR/eiem_lua.lib" ]; then
      NEED_LUA=1
      break
    fi
  done
fi

if [ "$NEED_LUA" -eq 1 ]; then
  echo "[2/5] Building static Lua library (C++ unwinding) ..."
  for src in deps/lua/*.c; do
    base="$(basename "$src")"
    [ "$base" = "lua.c" ] || [ "$base" = "luac.c" ] && continue
    stem="${base%.c}"
    obj="$LUA_DIR/${stem}.obj"
    LUA_OBJS+=("$obj")
    clang-cl "${COMMON_CL_FLAGS[@]}" /TP /c "$src" "/Fo$obj"
  done
  llvm-lib /nologo "/out:$IMGUI_DIR/eiem_lua.lib" "${LUA_OBJS[@]}"
else
  echo "[2/5] Static Lua library up to date."
fi

# 3. Compile version resource
echo "[3/5] Compiling Windows resource src/version.rc ..."
llvm-rc /nologo \
  /I "$XWIN_DIR/sdk/include/um" \
  /I "$XWIN_DIR/sdk/include/shared" \
  /fo "$OUT_DIR/version.res" \
  src/version.rc

# 4. Compile & link eff.dll
echo "[4/5] Building Format 3-only eff.dll ..."
clang-cl "${COMMON_CL_FLAGS[@]}" /c \
  /DEIEM_FORMAT3_RUNTIME=1 \
  /DEIEM_STATIC_RUNTIME=1 \
  /DEIEM_ANIMATION_ACL \
  /Ideps/minhook_lib/include \
  /Ideps/acl/includes \
  /Ideps/rtm/includes \
  src/eiem_resource_entry.cpp \
  "/Fo$OUT_DIR/eff_resource_entry.obj"

lld-link /nologo /DLL /DEBUG /OPT:REF /OPT:ICF /INCREMENTAL:NO /ignore:4099 \
  /NODEFAULTLIB:MSVCRT \
  "${LINK_LIBPATHS[@]}" \
  "/OUT:$OUT_DIR/eff.dll" \
  "/PDB:$OUT_DIR/eff.pdb" \
  "$OUT_DIR/eff_resource_entry.obj" \
  "$OUT_DIR/version.res" \
  deps/minhook_lib/lib/libMinHook.x64.lib \
  bcrypt.lib user32.lib

# 5. Verify DLL markers, generate package-protocol.json, copy eff.ini
echo "[5/5] Verifying eff.dll and writing package-protocol.json ..."
python3 tools/diagnostics/verify_demand_loading_probe.py "$OUT_DIR/eff.dll" --format3-runtime

python3 - "$OUT_DIR/package-protocol.json" <<'PYEOF'
import json, re, sys
from pathlib import Path

header = Path("src/eiem_package_protocol.h").read_text(encoding="utf-8")
def read_contract(name):
    m = re.search(rf'constexpr const char\* {name}\s*=\s*"([^"]+)"', header)
    if not m:
        raise RuntimeError(f"Missing protocol field {name}")
    return m.group(1)

structures = {}
for key, field in [
    ("manifest", "manifestStructure"),
    ("author", "authorStructure"),
    ("resource", "resourceStructure"),
    ("current", "currentStructure"),
    ("modSet", "setStructure"),
    ("runtimeRules", "ruleStructure"),
    ("manifestEncoding", "ruleEncoding"),
]:
    structures[key] = read_contract(field)
structures["manifestInputs"] = [
    structures["manifestEncoding"],
    "self-described-roots/le64",
    "legacy-root-markers/le64",
    "legacy-root-addresses/le64",
]
for field in [
    "compiledObjects",
    "resourcePayloads",
    "compiledInputView",
    "compiledRuntimeIndex",
    "compiledModStore",
    "semanticRendererReplay",
    "shapeAnimation",
    "shapeAnimationPlayback",
    "materialAnimation",
    "effectAttachment",
    "effectTarget",
    "standaloneEffect",
]:
    structures[field] = read_contract(field)

declaration = {
    "format": "EFF_OFFLINE_PACKAGE_PROTOCOL",
    "compiledMod": read_contract("compiledRuntimeIndex"),
    "compiledModStore": read_contract("compiledModStore"),
    "resourceUpdate": read_contract("resourceUpdate"),
    "structures": structures,
}
Path(sys.argv[1]).write_text(json.dumps(declaration, indent=2) + "\n", encoding="utf-8")
PYEOF

cp -f config/eff.ini "$OUT_DIR/eff.ini"
echo "[OK] Built $OUT_DIR/eff.dll successfully."
