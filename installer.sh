#!/usr/bin/env bash
#
# installer.sh - Linux-Gegenstück zu installer.iss
#
# compile.sh hängt an dieses Skript das gepackte Programm an; das Ergebnis ist
# Installer-Output/Astocad-Self-<typ>-Setup.run. Einzeln gestartet tut es nichts.
# Installiert wird nur für den aktuellen Benutzer, ohne sudo (wie PrivilegesRequired=lowest).

set -euo pipefail

APP_NAME="Astocad-Self"
DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
INSTALL_DIR="$HOME/.local/opt/$APP_NAME"
MARKER=".astocad-self-installation"      # Kennzeichnet Ordner, die dieses Setup ersetzen darf
DESKTOP_ICON=
ASSUME_YES=0

die() { printf '\nFEHLER: %s\n' "$1" >&2; exit 1; }

usage() {
    cat <<USAGE
$APP_NAME Setup

  --dir ORDNER         Zielordner (Standard: $INSTALL_DIR)
  --desktop-icon       Symbol auf der Arbeitsfläche anlegen
  --no-desktop-icon    Kein Symbol auf der Arbeitsfläche
  -y, --yes            Keine Fragen stellen
  -h, --help           Diese Hilfe
USAGE
}

while (( $# )); do
    case "$1" in
        --dir)             [[ -n "${2:-}" ]] || die "--dir braucht einen Ordner."; INSTALL_DIR="$2"; shift ;;
        --desktop-icon)    DESKTOP_ICON=1 ;;
        --no-desktop-icon) DESKTOP_ICON=0 ;;
        -y|--yes)          ASSUME_YES=1 ;;
        -h|--help)         usage; exit 0 ;;
        *)                 usage >&2; die "Unbekannte Option: $1" ;;
    esac
    shift
done

[[ $EUID -ne 0 ]] || die "Bitte ohne sudo starten, installiert wird nur für den eigenen Benutzer."
command -v xz >/dev/null || die "'xz' fehlt. Installieren mit: sudo apt install xz-utils"

SELF="$(readlink -f -- "${BASH_SOURCE[0]}")"
PAYLOAD_LINE="$(awk '/^__PAYLOAD__$/ {print NR + 1; exit}' "$SELF")"
[[ -n "$PAYLOAD_LINE" && -n "$(tail -n "+$PAYLOAD_LINE" "$SELF" | head -c 1 | tr '\0' x)" ]] \
    || die "Diese Datei enthält kein Programm. Bitte die von compile.sh erzeugte .run-Datei starten."

# Ohne Terminal (z. B. Doppelklick) kann nichts gefragt werden -> Standardwerte
[[ -t 0 ]] || ASSUME_YES=1

if (( ! ASSUME_YES )); then
    read -rp "Zielordner [$INSTALL_DIR]: " answer
    [[ -z "$answer" ]] || INSTALL_DIR="${answer/#\~/$HOME}"
    if [[ -z "$DESKTOP_ICON" ]]; then
        read -rp "Symbol auf der Arbeitsfläche anlegen? [j/N]: " answer
        [[ "$answer" == [jJyY]* ]] && DESKTOP_ICON=1
    fi
fi
DESKTOP_ICON="${DESKTOP_ICON:-0}"
INSTALL_DIR="$(realpath -m -- "$INSTALL_DIR")"

# Sicherheitsnetz: niemals einen fremden, gefüllten Ordner ersetzen (z. B. --dir ~/Dokumente)
if [[ -e "$INSTALL_DIR" && ! -f "$INSTALL_DIR/$MARKER" ]]; then
    [[ -d "$INSTALL_DIR" && -z "$(ls -A -- "$INSTALL_DIR")" ]] \
        || die "$INSTALL_DIR existiert schon und stammt nicht von diesem Setup. Bitte anderen Ordner wählen."
fi

# Erst vollständig daneben entpacken, dann tauschen: Schlägt etwas fehl, bleibt die alte Version heil.
mkdir -p -- "$(dirname -- "$INSTALL_DIR")"
TMP_DIR="$(mktemp -d -- "$INSTALL_DIR.neu.XXXXXX")"
trap 'rm -rf -- "$TMP_DIR"' EXIT
echo "Entpacke nach $INSTALL_DIR ..."
tail -n "+$PAYLOAD_LINE" "$SELF" | xz -dc -T0 | tar -C "$TMP_DIR" -xf - \
    || die "Entpacken fehlgeschlagen (Datei beschädigt oder Speicherplatz voll?)."
chmod 755 "$TMP_DIR"
touch "$TMP_DIR/$MARKER"

DESKTOP_DIR="$(xdg-user-dir DESKTOP 2>/dev/null || echo "$HOME/Desktop")"
MENU_FILE="$DATA_HOME/applications/astocad-self.desktop"
ICON_FILE="$DATA_HOME/icons/hicolor/scalable/apps/astocad-self.svg"
DESKTOP_FILE="$DESKTOP_DIR/astocad-self.desktop"
BIN_LINK="$HOME/.local/bin/astocad-self"

# Deinstallation: %q schützt Pfade mit Leer- und Sonderzeichen
{
    printf '#!/usr/bin/env bash\n# Entfernt %s. Einstellungen und Makros bleiben erhalten.\nset -eu\n' "$APP_NAME"
    printf 'DIR=%q\nMARKER=%q\nBIN_LINK=%q\nUSER_DIR=%q\n' \
        "$INSTALL_DIR" "$MARKER" "$BIN_LINK" "$DATA_HOME/$APP_NAME"
    printf 'FILES=(%q %q %q)\n' "$MENU_FILE" "$ICON_FILE" "$DESKTOP_FILE"
    cat <<'UNINSTALL'
[ -f "$DIR/$MARKER" ] || { echo "In $DIR ist nichts installiert." >&2; exit 1; }
rm -f -- "${FILES[@]}"
if [ -L "$BIN_LINK" ] && [ "$(readlink -- "$BIN_LINK")" = "$DIR/bin/astocad-self" ]; then rm -f -- "$BIN_LINK"; fi
rm -rf -- "$DIR"
command -v update-desktop-database >/dev/null && update-desktop-database "$(dirname -- "${FILES[0]}")" || true
echo "Astocad-Self wurde entfernt."
echo "Einstellungen und Makros liegen weiterhin in: $USER_DIR"
UNINSTALL
} > "$TMP_DIR/uninstall.sh"
chmod 755 "$TMP_DIR/uninstall.sh"

rm -rf -- "$INSTALL_DIR"
mv -T -- "$TMP_DIR" "$INSTALL_DIR"
trap - EXIT

# Menüeintrag, Icon, Terminal-Befehl
# Icon= zeigt direkt auf die Bilddatei: Einen neu angelegten Symbolordner kennt die laufende
# KDE-Oberfläche sonst erst nach dem nächsten Anmelden und zeigt so lange ein leeres Symbol.
mkdir -p -- "$(dirname -- "$MENU_FILE")" "$(dirname -- "$ICON_FILE")" "$(dirname -- "$BIN_LINK")"
cp -- "$INSTALL_DIR/Astocad-Self.svg" "$ICON_FILE"
cat > "$MENU_FILE" <<DESKTOP
[Desktop Entry]
Type=Application
Name=$APP_NAME
GenericName=CAD Application
GenericName[de]=CAD-Anwendung
Comment=Feature based Parametric Modeler
Comment[de]=Feature-basierter parametrischer Modellierer
Exec="$INSTALL_DIR/bin/astocad-self" %F
Icon=$INSTALL_DIR/Astocad-Self.png
Terminal=false
Categories=Graphics;Science;Engineering;
StartupNotify=true
DESKTOP
chmod 755 "$MENU_FILE"
# Dieselbe Verknüpfung im Programmordner: Skripte können unter Linux kein eigenes Symbol haben,
# der Dateimanager zeigt aber das Symbol einer .desktop-Datei an.
cp -- "$MENU_FILE" "$INSTALL_DIR/$APP_NAME.desktop"
if [[ ! -e "$BIN_LINK" || -L "$BIN_LINK" ]]; then ln -sfn -- "$INSTALL_DIR/bin/astocad-self" "$BIN_LINK"; fi

# Eine schon vorhandene Verknüpfung immer mit aktualisieren
if (( DESKTOP_ICON )) || [[ -e "$DESKTOP_FILE" ]]; then
    mkdir -p -- "$DESKTOP_DIR"
    cp -- "$MENU_FILE" "$DESKTOP_FILE"      # cp behält das Ausführbar-Recht, sonst fragt KDE nach
    chmod 755 "$DESKTOP_FILE"
fi
if command -v update-desktop-database >/dev/null; then
    update-desktop-database "$(dirname -- "$MENU_FILE")" || true
fi

echo
echo "$APP_NAME wurde installiert."
echo "  Starten:         über das Startmenü oder mit: astocad-self"
echo "  Deinstallieren:  $INSTALL_DIR/uninstall.sh"

if (( ! ASSUME_YES )); then
    read -rp "$APP_NAME jetzt starten? [J/n]: " answer
    if [[ "$answer" != [nN]* ]]; then
        setsid "$INSTALL_DIR/bin/astocad-self" >/dev/null 2>&1 </dev/null &
    fi
fi
exit 0
__PAYLOAD__
