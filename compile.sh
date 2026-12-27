#!/usr/bin/env bash
#
# compile.sh - Baut Astocad-Self (FreeCAD) unter Linux und erstellt den Installer.
#              Linux-Gegenstück zu compile.ps1
#
# Ablauf:
#   1. Voraussetzungen prüfen (Pixi, git, tar, xz, Speicherplatz)
#   2. Konfigurieren und kompilieren (Pixi / CMake / Ninja)
#   3. Staging-Verzeichnis dist/<release|debug> befüllen
#   4. Launcher Astocad-Self erzeugen
#   5. Funktionstest des Staging-Verzeichnisses
#   6. Installer Installer-Output/Astocad-Self-<typ>-Setup.run erstellen
#
# Aufruf: ./compile.sh --help

set -euo pipefail

# Alle Pfade sind relativ zum Repo-Root -> unabhängig vom Aufrufort dorthin wechseln.
cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")"
REPO_ROOT="$PWD"

# ==========================================
# Hilfsfunktionen
# ==========================================
if [[ -t 1 ]]; then
    C_RED=$'\e[31m' C_GREEN=$'\e[32m' C_YELLOW=$'\e[33m' C_CYAN=$'\e[36m' C_OFF=$'\e[0m'
else
    C_RED='' C_GREEN='' C_YELLOW='' C_CYAN='' C_OFF=''
fi

STEP="Start"
step() { STEP="$1"; printf '\n%s==> %s%s\n' "$C_CYAN" "$1" "$C_OFF"; }
info() { printf '%s\n' "$1"; }
ok()   { printf '%s%s%s\n' "$C_GREEN" "$1" "$C_OFF"; }
warn() { printf '%s%s%s\n' "$C_YELLOW" "$1" "$C_OFF" >&2; }

# Bricht mit Meldung ab: stop_build "Meldung" ["Hinweis"]
stop_build() {
    {
        printf '\n%s==========================================\n' "$C_RED"
        printf '[ABBRUCH] %s%s\n' "$1" "$C_OFF"
        [[ -n "${2:-}" ]] && printf '%s%s%s\n' "$C_YELLOW" "$2" "$C_OFF"
        printf '%s==========================================%s\n' "$C_RED" "$C_OFF"
    } >&2
    exit 1
}

# set -e beendet das Skript beim ersten Fehler; hier wird nur noch gesagt, wo es war.
trap 'rc=$?; stop_build "Fehler in \"$STEP\" (Zeile $LINENO, Code: $rc)" \
     "Das Skript wird gestoppt, um fehlerhafte Pakete zu verhindern."' ERR

usage() {
    cat <<'USAGE'
Aufruf: ./compile.sh [Optionen] [-- weitere CMake-Optionen]

  -d, --debug          Debug-Build statt Release
  -j, --jobs N         Anzahl paralleler Compiler-Jobs (Standard: automatisch)
      --no-installer   Nach dem Staging aufhören (schneller; Start über
                       dist/<typ>/bin/astocad-self)
      --package-only   Nicht kompilieren, vorhandenen Build nur neu verpacken
  -h, --help           Diese Hilfe

Beispiele:
  ./compile.sh
  ./compile.sh --debug --no-installer
  ./compile.sh -- -DBUILD_FEM=OFF
USAGE
}

# ==========================================
# Konfiguration
# ==========================================
BUILD_TYPE=release
JOBS=
MAKE_INSTALLER=1
COMPILE=1
CMAKE_EXTRA=()

while (( $# )); do
    case "$1" in
        -d|--debug)     BUILD_TYPE=debug ;;
        -j|--jobs)
            [[ "${2:-}" =~ ^[1-9][0-9]*$ ]] || stop_build "--jobs braucht eine Zahl, z. B. --jobs 8"
            JOBS="$2"; shift ;;
        --no-installer) MAKE_INSTALLER=0 ;;
        --package-only) COMPILE=0 ;;
        -h|--help)      usage; exit 0 ;;
        --)             shift; CMAKE_EXTRA=("$@"); break ;;
        *)              usage >&2; stop_build "Unbekannte Option: $1" ;;
    esac
    shift
done

BUILD_DIR="$REPO_ROOT/build/$BUILD_TYPE"
DIST_DIR="$REPO_ROOT/dist/$BUILD_TYPE"
PIXI_ENV="$REPO_ROOT/.pixi/envs/default"
OUTPUT_DIR="$REPO_ROOT/Installer-Output"
OUTPUT_FILE="$OUTPUT_DIR/Astocad-Self-$BUILD_TYPE-Setup.run"

info "${C_CYAN}=========================================="
info " Starte Build im Modus: ${BUILD_TYPE^^}"
info "==========================================${C_OFF}"

# ==========================================
# 1. Voraussetzungen prüfen
# ==========================================
step "[1/6] Prüfe Voraussetzungen..."

[[ "$(uname -s)" == Linux ]] || stop_build "Dieses Skript ist nur für Linux (Windows: compile.ps1)."
[[ $EUID -ne 0 ]] || stop_build "Bitte nicht als root/sudo starten." \
    "Es wird nichts systemweit installiert, und root würde Dateien im Repo unbeschreibbar machen."

# Pixi (notfalls aus dem Standard-Installationsordner in den PATH holen)
if ! command -v pixi >/dev/null && [[ -x "$HOME/.pixi/bin/pixi" ]]; then
    export PATH="$HOME/.pixi/bin:$PATH"
fi
command -v pixi >/dev/null || stop_build "Pixi ist nicht installiert oder nicht im PATH!" \
    "Installationsbefehl: curl -fsSL https://pixi.sh/install.sh | bash   (danach neues Terminal öffnen)"

for tool in git tar xz ldd; do
    command -v "$tool" >/dev/null || stop_build "Das Programm '$tool' fehlt!" \
        "Installationsbefehl: sudo apt install git tar xz-utils libc-bin"
done

[[ -f installer.sh ]] || stop_build "installer.sh fehlt (muss neben compile.sh liegen)."

# Umgebung (ca. 6 GB) + Build + Staging + Installer
free_gb=$(( $(df -Pk . | awk 'NR==2 {print $4}') / 1024 / 1024 ))
(( free_gb >= 30 )) || warn "Nur noch $free_gb GB frei. Für einen ersten Build sind ca. 30 GB empfehlenswert."

# Compiler, Linker, Qt, OpenCASCADE usw. liefert alles Pixi - es sind keine -dev-Pakete nötig.
ok "Alle Tools vorhanden ($(pixi --version), git, tar, xz)."

# --locked: exakt die Versionen aus pixi.lock verwenden und die Datei nie nebenbei ändern.
pixi_run() { pixi run --locked "$@"; }

# ==========================================
# 2. Konfigurieren & Kompilieren (Pixi / CMake / Ninja)
# ==========================================
if (( COMPILE )); then
    step "[2/6] Konfiguriere und kompiliere ($BUILD_TYPE)..."

    # 2.1 Submodule holen (OndselSolver, coin, pivy, GSL, AddonManager)
    pixi_run initialize

    # 2.2 CMake-Konfiguration
    #     Nicht "pixi run configure-release", weil dieser Task keine Optionen annimmt.
    #     Unter Linux nötig, damit sich das Ergebnis verschieben/installieren lässt:
    #       RELATIVE_RPATH=ON            Programme suchen ihre .so-Dateien relativ zu sich selbst
    #                                    statt fest in <Repo>/.pixi/...
    #       INSTALL_TO_SITEPACKAGES=OFF  sonst landet das Python-Paket "freecad" per absolutem
    #                                    Pfad in .pixi/ statt in dist/
    #       BUILD_DYNAMIC_LINK_PYTHON    wie beim offiziellen AppImage (package/bundle/build.sh)
    #       ENABLE_DEVELOPER_TESTS=OFF   spart die Kompilierung der C++-Unittests
    #     Die leeren *FLAGS entsprechen den configure-Tasks in pixi.toml.
    pixi_run env -u CMAKE_GENERATOR -u CMAKE_GENERATOR_PLATFORM \
        CFLAGS= CXXFLAGS= DEBUG_CFLAGS= DEBUG_CXXFLAGS= \
        cmake --preset "conda-linux-$BUILD_TYPE" \
            -D RELATIVE_RPATH=ON \
            -D INSTALL_TO_SITEPACKAGES=OFF \
            -D BUILD_DYNAMIC_LINK_PYTHON=OFF \
            -D ENABLE_DEVELOPER_TESTS=OFF \
            -D CMAKE_INSTALL_LIBDIR=lib \
            ${CMAKE_EXTRA[@]+"${CMAKE_EXTRA[@]}"}

    # 2.3 Kompilierung
    pixi_run cmake --build "$BUILD_DIR" ${JOBS:+--parallel "$JOBS"}
else
    step "[2/6] Kompilierung übersprungen (--package-only)"
    [[ -x "$BUILD_DIR/bin/FreeCAD" ]] || stop_build "Kein fertiger Build in build/$BUILD_TYPE gefunden." \
        "Bitte zuerst ohne --package-only bauen."
fi

# ==========================================
# 3. Staging-Verzeichnis befüllen (dist/release bzw. dist/debug)
# ==========================================
step "[3/6] Bereite Staging-Verzeichnis dist/$BUILD_TYPE vor..."

# Immer frisch anfangen, damit keine Dateien aus älteren Builds mit ins Paket rutschen.
rm -rf -- "${DIST_DIR:?}"
mkdir -p "$DIST_DIR/bin"

# 3.1 Laufzeitumgebung aus Pixi: Bibliotheken, Qt-Plugins, Python.
#     Weggelassen wird, was nur zum Bauen nötig ist (Auswahl wie in
#     package/bundle/linux/create_bundle.sh des AppImages).
info "Kopiere Laufzeitumgebung (Bibliotheken, Qt, Python)..."
excludes=(
    ./bin ./include ./sbin ./man ./doc ./cmake ./conda ./conda-meta ./condabin ./etc/conda
    './*-conda-linux-gnu' ./CACHEDIR.TAG ./__clobbers__
    ./lib/clang ./lib/cmake ./lib/gcc ./lib/node_modules ./lib/objects-Release ./lib/perl5
    ./lib/pkgconfig ./lib/qt6/bin ./libexec/gcc ./libexec/git-core
    './lib/libasan.*' './lib/libhwasan.*' './lib/liblsan.*' './lib/libtsan.*' './lib/libubsan.*'
    './lib/libgmock*' './lib/libgtest*' './lib/libnode.so*'
    './lib/libclang-cpp.so*' './lib/libclang.so*' './lib/libLLVM*.so*'
    './lib/libdrm*.so*'                 # muss zum Grafiktreiber des Systems passen
    './lib/python*/site-packages/conda' './lib/python*/site-packages/pre_commit'
    './lib/python*/site-packages/pyright*' './lib/python*/site-packages/pandas/tests'
    ./share/cmake './share/cmake-*' ./share/doc ./share/emacs ./share/git-core ./share/git-gui
    ./share/gitk ./share/gitweb ./share/gtk-doc ./share/info ./share/man ./share/swig ./share/vim
    '*.a' '*.h' '*.cmake' '*.pyc' '__pycache__'
)
tar -C "$PIXI_ENV" -cf - --wildcards --wildcards-match-slash \
    "${excludes[@]/#/--exclude=}" . | tar -C "$DIST_DIR" -xf -

# 3.2 Hilfsprogramme, die FreeCAD zur Laufzeit aufruft (z. B. ccx/gmsh für FEM).
#     bin/qt6.conf bleibt absichtlich draußen: Darin stehen absolute Pfade nach .pixi/.
for prog in python python3 python3.13 pip ccx gmsh dot unflatten pyside6-rcc; do
    if [[ -e "$PIXI_ENV/bin/$prog" ]]; then
        cp -a -- "$PIXI_ENV/bin/$prog" "$DIST_DIR/bin/"
    fi
done
[[ -f "$DIST_DIR/bin/pip" ]] && sed -i '1s|.*|#!/usr/bin/env python|' "$DIST_DIR/bin/pip"

# 3.3 FreeCAD selbst (Programme, Module, Daten)
info "Installiere FreeCAD nach dist/$BUILD_TYPE..."
pixi_run cmake --install "$BUILD_DIR" --prefix "$DIST_DIR" >"$BUILD_DIR/install.log" \
    || stop_build "cmake --install ist fehlgeschlagen." "Details: build/$BUILD_TYPE/install.log"

# Die FreeCAD-Menüeinträge gehören nicht ins Paket; der Installer legt einen eigenen an.
rm -f -- "$DIST_DIR/share/applications/org.freecad.FreeCAD.desktop"
# AstoCAD-Logo für Menüeintrag und Fenster. FreeCAD sucht "freecad" zuerst in icons/ des
# Programmordners; das restliche Aussehen bleibt unverändert.
cp -- package/bundle/branding/AstoCAD.svg "$DIST_DIR/Astocad-Self.svg"
cp -- package/bundle/branding/AstoCAD.png "$DIST_DIR/Astocad-Self.png"
mkdir -p "$DIST_DIR/icons"
cp -- package/bundle/branding/AstoCAD.svg "$DIST_DIR/icons/freecad.svg"

# ==========================================
# 4. Isolations-Launcher Astocad-Self erzeugen
# ==========================================
step "[4/6] Erzeuge Launcher Astocad-Self..."

# Entspricht Astocad-Self.exe: startet bin/FreeCAD mit eigenem Benutzerverzeichnis, damit sich
# Einstellungen/Makros nicht mit einer normalen FreeCAD-Installation vermischen. Die übrigen
# Variablen sind dieselben, die das offizielle AppImage setzt (AppDir/AppRun).
cat > "$DIST_DIR/bin/astocad-self" <<'LAUNCHER'
#!/usr/bin/env bash
set -eu
HERE="$(dirname -- "$(dirname -- "$(readlink -f -- "$0")")")"

# Eigenes Benutzerverzeichnis (unter Windows: %APPDATA%\Astocad-Self).
# FreeCAD ignoriert die Variablen, wenn der Ordner nicht existiert -> vorher anlegen.
USER_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/Astocad-Self"
mkdir -p -- "$USER_DIR"
export FREECAD_USER_HOME="$USER_DIR"
export FREECAD_USER_DATA="$USER_DIR"

# Mitgelieferte Python-Umgebung statt der des Systems
export PYTHONHOME="$HERE"
export PATH_TO_FREECAD_LIBDIR="$HERE/lib"
export SSL_CERT_FILE="$HERE/ssl/cacert.pem"
export GIT_SSL_CAINFO="$HERE/ssl/cacert.pem"

# Schriften, Tastatur und Mauszeiger des Systems finden
export FONTCONFIG_FILE=/etc/fonts/fonts.conf
export FONTCONFIG_PATH=/etc/fonts
export XKB_CONFIG_EXTRA_PATH="${XKB_CONFIG_EXTRA_PATH:-$HERE/share/xkeyboard-config-2}"
export XCURSOR_PATH="${XCURSOR_PATH:-$HOME/.local/share/icons:$HOME/.icons:/usr/share/icons:/usr/share/pixmaps:$HERE/share/icons}"

# Wie das AppImage standardmäßig X11 (unter Wayland: XWayland) verwenden.
# Natives Wayland testen: FREECAD_QT_QPA_PLATFORM=wayland astocad-self
export QT_QPA_PLATFORM="${FREECAD_QT_QPA_PLATFORM:-xcb}"
export QT_QPA_PLATFORMTHEME="${QT_QPA_PLATFORMTHEME:-xdgdesktopportal}"

# Ordnet das Fenster dem Menüeintrag astocad-self.desktop zu (Icon in der Taskleiste)
export FREECAD_DESKTOP_FILE=astocad-self

# "astocad-self --cmd ..." startet die Konsolenversion
if [ "${1:-}" = --cmd ]; then
    shift
    exec "$HERE/bin/FreeCADCmd" "$@"
fi
exec "$HERE/bin/FreeCAD" "$@"
LAUNCHER
chmod 755 "$DIST_DIR/bin/astocad-self"
ok "dist/$BUILD_TYPE/bin/astocad-self erstellt."

# ==========================================
# 5. Funktionstest
# ==========================================
step "[5/6] Teste das Staging-Verzeichnis..."

# 5.1 Alle Bibliotheken müssen aus dist/ kommen (glibc ausgenommen). Sonst liefe das Programm
#     nur, solange das Repo mit .pixi/ an Ort und Stelle bleibt. Nur "name => pfad" zählt;
#     per LD_PRELOAD eingeschleuste Bibliotheken (z. B. MangoHud) sind keine Abhängigkeiten.
glibc='^[[:space:]]*(linux-vdso\.so\.[0-9]+|([^ ]*/)?ld-linux[^ ]*|lib(c|m|mvec|dl|pthread|rt|util|resolv|anl)\.so\.[0-9]+) '
for exe in FreeCAD FreeCADCmd; do
    foreign="$(env -u LD_LIBRARY_PATH ldd "$DIST_DIR/bin/$exe" | grep -F ' => ' | grep -vF "=> $DIST_DIR/" | grep -vE "$glibc" || true)"
    [[ -z "$foreign" ]] || stop_build "$exe lädt Bibliotheken von außerhalb des Pakets:" "$foreign"
done

# 5.2 Startet das Programm, und funktioniert Python samt 3D-Bibliothek?
#     Eigenes XDG_DATA_HOME, damit der Test keine echten Einstellungen anfasst.
test_home="$(mktemp -d)"
run_cmd() { XDG_DATA_HOME="$test_home" "$DIST_DIR/bin/astocad-self" --cmd --safe-mode "$@" </dev/null; }
run_cmd --version || stop_build "Das gebaute Programm startet nicht."
run_cmd --console "from pivy import coin; import freecad; print('Python/Pivy OK:', coin.SoDB.getVersion())" \
    | tee "$test_home/out"
grep -q 'Python/Pivy OK:' "$test_home/out" || stop_build "Python/Pivy lässt sich nicht laden."
rm -rf -- "$test_home"
ok "Funktionstest bestanden."

if (( ! MAKE_INSTALLER )); then
    printf '\n'
    ok "Fertig (ohne Installer). Starten mit: ./dist/$BUILD_TYPE/bin/astocad-self"
    exit 0
fi

# ==========================================
# 6. Installer erstellen
# ==========================================
step "[6/6] Erstelle Setup (${OUTPUT_FILE##*/}), das Komprimieren dauert ein paar Minuten..."

# Selbstentpackendes Archiv: installer.sh + angehängtes tar.xz. Erst als .part schreiben, damit
# nach einem Abbruch kein halber Installer herumliegt.
mkdir -p "$OUTPUT_DIR"
cat installer.sh > "$OUTPUT_FILE.part"
tar -C "$DIST_DIR" --owner=0 --group=0 --exclude=__pycache__ -cf - . | xz -T0 -6 >> "$OUTPUT_FILE.part"
chmod 755 "$OUTPUT_FILE.part"
mv -f -- "$OUTPUT_FILE.part" "$OUTPUT_FILE"

printf '\n'
ok "========================================================"
ok " Installer erfolgreich erstellt! ($(du -h "$OUTPUT_FILE" | cut -f1))"
ok " Datei: ./Installer-Output/${OUTPUT_FILE##*/}"
ok "========================================================"
