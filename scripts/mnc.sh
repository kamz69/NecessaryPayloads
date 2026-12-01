#!/usr/bin/env bash

################  MY NETWORK SCAN (MNC) ###################

set -o pipefail

# ----- Couleurs & helpers d'affichage -----
BOLD="\e[1m"; DIM="\e[2m"; RED="\e[31m"; GREEN="\e[32m"; YELLOW="\e[33m"; CYAN="\e[36m"; RESET="\e[0m"

info() { echo -e "${CYAN}[*]${RESET} $*"; }
ok()   { echo -e "${GREEN}[+]${RESET} $*"; }
warn() { echo -e "${YELLOW}[!]${RESET} $*" >&2; }
die()  { echo -e "${RED}[x]${RESET} $*" >&2; exit 1; }

# Pose une question oui/non. $1 = question, $2 = réponse par défaut (o/n)
ask_yn() {
    local ans
    read -r -p "$(echo -e "${YELLOW}[?]${RESET} $1 ")" ans
    ans=${ans:-$2}
    [[ $ans =~ ^[oOyY] ]]
}

# ----- Banner d'information -----
print_banner() {
    echo -e "${CYAN}##########################################################${RESET}"
    echo -e "${CYAN}################  ${BOLD}MY NETWORK SCAN (MNC)${RESET}${CYAN}  ################${RESET}"
    echo -e "${CYAN}##########################################################${RESET}"
    echo
    echo -e "${BOLD}Description :${RESET}"
    echo "  Outil de network scan. Fournir en entrée un fichier texte (scope) contenant"
    echo "  des IP ou des CIDR (une par ligne). Le script étend les CIDR en IPs, détecte"
    echo "  (optionnellement) les hôtes UP, scanne les ports et lance des scans de vulnérabilités."
    echo
    echo -e "${BOLD}Fichiers générés (dans le dossier de sortie) :${RESET}"
    echo "  - mnc_detailed_scope.txt   : scope détaillé (IPs après expansion des CIDR)"
    echo "  - mnc_ips_up.txt           : hôtes répondant au ping (si découverte activée)"
    echo "  - mnc_accessible_ports.txt : ports accessibles détectés (naabu)"
    echo "  - mnc_webservers.txt       : services web découverts (httpx)"
    echo "  - mnc_webVulns.txt         : vulnérabilités web (nuclei)"
    echo "  - mnc_infraVulns.txt       : vulnérabilités infra (nuclei)"
    echo
    echo -e "${DIM}Dépendances : prips, naabu, httpx (ProjectDiscovery), nuclei${RESET}"
    echo
    echo -e "${CYAN}----------------------------------------------------------${RESET}"
}

# ----- Aide -----
print_usage() {
    cat <<EOF
Usage: $0 [options] <scope_file>

Options :
  -f FICHIER   Fichier scope (alternative à l'argument positionnel)
  -p           Faire la découverte d'hôtes par ping (comportement d'origine)
  -P           Ne PAS faire de ping : toutes les IPs du scope sont scannées
               (utile quand l'ICMP est filtré mais que des services sont exposés)
  -m MODE      Mode de scan de ports : auto | full | top1000 | top100 | web | <liste>
               web = ports web courants (80,443,8080,8443,...)
               ex. -m 22,80,443,8000-8100   (défaut : auto)
  -r RATE      Débit naabu pour le scan de ports (défaut : 70000 en full, 20000 sinon)
  -T MS        Timeout naabu en millisecondes (défaut : 1000)
  -t MIN       Seuil en minutes au-delà duquel le mode auto passe en top1000 (défaut : 120)
  -o DOSSIER   Dossier de sortie (défaut : mnc_<date>_<heure>)
  -W           Ne pas lancer le scan de vulnérabilités web
  -I           Ne pas lancer le scan de vulnérabilités infra
  -y           Mode non interactif : aucune question, valeurs par défaut
  -h           Afficher cette aide

Sans -p / -P / -m, le script pose la question en mode interactif.

Exemples :
  $0 scope.txt                     # mode interactif
  $0 -P -m top1000 scope.txt       # sans ping, top 1000 ports
  $0 -P -m web scope.txt           # sans ping, ports web uniquement
  $0 -y -P -W -o audit_client scope.txt
EOF
}

# ----- Valeurs par défaut -----
SCOPE_FILE=""
DO_PING=""            # vide = on demande (ou true en mode -y)
PORT_MODE=""          # vide = on demande (ou auto en mode -y)
RATE_PORTS=""
NAABU_TIMEOUT=1000
MAX_MINUTES=120
SEC_PER_IP=10         # base d'estimation : un scan full d'une IP en ~10 s
OUT_DIR=""
DO_WEB=true
DO_INFRA=true
INTERACTIVE=true
RAPID_SCAN=false

# Ports web complémentaires (utilisés si le scan de ports est partiel)
WEB_PORTS="80,81,440,441,442,443,591,2082,2087,3000,5000,7001,8000,8008,8015,8080,8081,8082,8083,8088,8181,8443,8888,9000,9080,9090,9443,9990,10443,65443,65444"

# Ports scannés par le mode "web" (-m web)
WEB_MODE_PORTS="80,443,441,442,8000,8443,440,8008,8015,8083,8081,8080,8082,8181,9080,9443,9990,65444,65443,1194,7001"

# ----- Lecture des options -----
while getopts ":f:pPm:r:T:t:o:WIyh" opt; do
    case $opt in
        f) SCOPE_FILE=$OPTARG ;;
        p) DO_PING=true ;;
        P) DO_PING=false ;;
        m) PORT_MODE=$OPTARG ;;
        r) RATE_PORTS=$OPTARG ;;
        T) NAABU_TIMEOUT=$OPTARG ;;
        t) MAX_MINUTES=$OPTARG ;;
        o) OUT_DIR=$OPTARG ;;
        W) DO_WEB=false ;;
        I) DO_INFRA=false ;;
        y) INTERACTIVE=false ;;
        h) print_banner; print_usage; exit 0 ;;
        :) print_usage; die "L'option -$OPTARG attend une valeur." ;;
        \?) print_usage; die "Option inconnue : -$OPTARG" ;;
    esac
done
shift $((OPTIND - 1))

[ -z "$SCOPE_FILE" ] && [ $# -ge 1 ] && SCOPE_FILE=$1

print_banner

[ -z "$SCOPE_FILE" ] && { print_usage; exit 1; }
[ -f "$SCOPE_FILE" ] || die "Fichier $SCOPE_FILE introuvable."

# Pas de terminal (cron, pipe...) => pas de questions
[ -t 0 ] || INTERACTIVE=false

for v in "$NAABU_TIMEOUT" "$MAX_MINUTES" ${RATE_PORTS:+"$RATE_PORTS"}; do
    [[ $v =~ ^[0-9]+$ ]] || die "Valeur numérique attendue, reçu : $v"
done

# ----- Vérification des dépendances -----
check_dep() { command -v "$1" >/dev/null 2>&1 || die "Dépendance manquante : $1"; }

check_dep naabu
grep -q '/' "$SCOPE_FILE" && check_dep prips
if $DO_WEB; then
    check_dep httpx
    # Piège classique : le paquet Python "httpx" installe aussi une commande httpx
    httpx -h 2>&1 | grep -q -- '-silent' || \
        warn "La commande 'httpx' ne semble pas être celle de ProjectDiscovery (conflit avec le httpx Python ?)"
fi
{ $DO_WEB || $DO_INFRA; } && check_dep nuclei

[ "$EUID" -ne 0 ] && warn "Pas root : naabu ne pourra pas faire de SYN scan ni de ping ICMP (bascule en connect scan, plus lent)."

# ----- Dossier de sortie -----
OUT_DIR=${OUT_DIR:-mnc_$(date +%Y%m%d_%H%M%S)}
mkdir -p "$OUT_DIR" || die "Impossible de créer $OUT_DIR"

TEMP_IPS="$OUT_DIR/mnc_detailed_scope.txt"
UP_IPS="$OUT_DIR/mnc_ips_up.txt"
OUTPUT_FILE="$OUT_DIR/mnc_accessible_ports.txt"
WEBSERVERS="$OUT_DIR/mnc_webservers.txt"
WEBVULNS="$OUT_DIR/mnc_webVulns.txt"
INFRAVULNS="$OUT_DIR/mnc_infraVulns.txt"

trap 'echo; warn "Interruption : résultats partiels dans $OUT_DIR"; exit 130' INT TERM

info "Résultats enregistrés dans : $OUT_DIR"

# ===================================================================
# Étape 1 : Expansion des CIDR en IPs
# ===================================================================
info "Expansion des CIDR..."
: > "$TEMP_IPS"
while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}                     # retire les commentaires
    line=$(tr -d '[:space:]' <<< "$line") # retire espaces et \r (fichiers Windows)
    [ -z "$line" ] && continue
    if [[ $line == */* ]]; then
        prips "$line" >> "$TEMP_IPS" || warn "CIDR invalide ignoré : $line"
    else
        echo "$line" >> "$TEMP_IPS"
    fi
done < "$SCOPE_FILE"

sort -u -V -o "$TEMP_IPS" "$TEMP_IPS"
TOTAL_IPS=$(wc -l < "$TEMP_IPS")
[ "$TOTAL_IPS" -eq 0 ] && die "Le scope est vide."
info "Total IPs dans le scope : $TOTAL_IPS"

# ===================================================================
# Étape 2 (optionnelle) : Découverte des hôtes UP
# ===================================================================
if [ -z "$DO_PING" ]; then
    if $INTERACTIVE; then
        echo "    Certains hôtes filtrent l'ICMP mais exposent quand même des services."
        if ask_yn "Effectuer la découverte d'hôtes par ping ? [O/n]" o; then
            DO_PING=true
        else
            DO_PING=false
        fi
    else
        DO_PING=true
    fi
fi

PING_ARGS=()
if $DO_PING; then
    info "Vérification des IPs UP..."
    naabu -silent -sn -ping -rate 10000 < "$TEMP_IPS" | sort -u -V > "$UP_IPS"
    TOTAL_UP=$(wc -l < "$UP_IPS")
    info "IPs UP : $TOTAL_UP / $TOTAL_IPS"

    if [ "$TOTAL_UP" -eq 0 ]; then
        warn "Aucun hôte n'a répondu au ping."
        if $INTERACTIVE && ask_yn "Continuer en scannant tout le scope sans ping ? [O/n]" o; then
            DO_PING=false
        else
            die "Arrêt : aucune cible. Relancer avec -P pour ignorer le ping."
        fi
    fi
fi

if $DO_PING; then
    TARGETS="$UP_IPS"
else
    info "Découverte d'hôtes désactivée : toutes les IPs du scope seront scannées."
    TARGETS="$TEMP_IPS"
    PING_ARGS=(-Pn)   # dit à naabu de ne pas filtrer les hôtes qui ne répondent pas
fi
TOTAL_TARGETS=$(wc -l < "$TARGETS")

# ===================================================================
# Étape 3 : Scan des ports avec naabu
# ===================================================================
ESTIMATED=$(( TOTAL_TARGETS * SEC_PER_IP / 60 ))
info "Cibles : $TOTAL_TARGETS — temps estimé pour un scan full : ${ESTIMATED} min"

if [ "$ESTIMATED" -gt "$MAX_MINUTES" ]; then SUGGESTED=top1000; else SUGGESTED=full; fi

if [ -z "$PORT_MODE" ]; then
    if $INTERACTIVE; then
        read -r -p "$(echo -e "${YELLOW}[?]${RESET} Mode de scan [full/top1000/top100/web/liste de ports] (défaut : $SUGGESTED) : ")" PORT_MODE
    fi
    PORT_MODE=${PORT_MODE:-auto}
fi
[ "$PORT_MODE" = "auto" ] && PORT_MODE=$SUGGESTED

case $PORT_MODE in
    full)
        PORT_ARGS=(-top-ports full); RAPID_SCAN=false; DEFAULT_RATE=70000 ;;
    top1000)
        PORT_ARGS=(-top-ports 1000); RAPID_SCAN=true; DEFAULT_RATE=20000 ;;
    top100)
        PORT_ARGS=(-top-ports 100); RAPID_SCAN=true; DEFAULT_RATE=20000 ;;
    web)
        # Scan ciblé web : pas de scan complémentaire des WEB_PORTS ensuite
        PORT_ARGS=(-p "$WEB_MODE_PORTS"); RAPID_SCAN=false; DEFAULT_RATE=20000 ;;
    *)
        [[ $PORT_MODE =~ ^[0-9,-]+$ ]] || die "Mode de scan invalide : $PORT_MODE"
        PORT_ARGS=(-p "$PORT_MODE"); RAPID_SCAN=true; DEFAULT_RATE=20000 ;;
esac
RATE_PORTS=${RATE_PORTS:-$DEFAULT_RATE}

info "Scan des ports (mode : $PORT_MODE, rate : $RATE_PORTS)..."
naabu -list "$TARGETS" "${PORT_ARGS[@]}" "${PING_ARGS[@]}" \
      -rate "$RATE_PORTS" -timeout "$NAABU_TIMEOUT" -silent \
    | sort -u -V > "$OUTPUT_FILE"

ok "Scan de ports terminé : $(wc -l < "$OUTPUT_FILE") ports ouverts → $OUTPUT_FILE"

# ===================================================================
# Étape 4 : Scan de vulnérabilités web (httpx + nuclei)
# ===================================================================
if $DO_WEB; then
    info "Détection des services web..."
    {
        httpx -l "$OUTPUT_FILE" -silent
        # Si le scan de ports est partiel, on complète avec les ports web courants
        if $RAPID_SCAN; then
            naabu -list "$TARGETS" -p "$WEB_PORTS" "${PING_ARGS[@]}" -rate 20000 \
                  -timeout "$NAABU_TIMEOUT" -silent | httpx -silent
        fi
    } | sort -u > "$WEBSERVERS"

    if [ -s "$WEBSERVERS" ]; then
        info "Scan de vulnérabilités web avec Nuclei ($(wc -l < "$WEBSERVERS") services)..."
        nuclei -l "$WEBSERVERS" -max-host-error 10 -as -rate-limit 40 -stats -silent -o "$WEBVULNS"
        ok "Scan de vulns web terminé → $WEBVULNS"
    else
        warn "Aucun service web détecté, scan nuclei web ignoré."
    fi
else
    info "Scan web désactivé (-W)."
fi

# ===================================================================
# Étape 5 : Scan de vulnérabilités infra (nuclei)
# ===================================================================
if $DO_INFRA; then
    if [ -s "$OUTPUT_FILE" ]; then
        info "Scan de vulnérabilités infra avec Nuclei..."
        nuclei -l "$OUTPUT_FILE" -max-host-error 10 -tags network -rate-limit 30 -stats -silent -o "$INFRAVULNS"
        ok "Scan de vulns infra terminé → $INFRAVULNS"
    else
        warn "Aucun port ouvert, scan nuclei infra ignoré."
    fi
else
    info "Scan infra désactivé (-I)."
fi

# ----- Récapitulatif -----
count() { [ -f "$1" ] && wc -l < "$1" || echo "-"; }
echo
echo -e "${CYAN}----------------------- Récapitulatif -----------------------${RESET}"
echo "  IPs dans le scope      : $TOTAL_IPS"
echo "  Cibles scannées        : $TOTAL_TARGETS $($DO_PING && echo '(ping)' || echo '(sans ping)')"
echo "  Ports ouverts          : $(count "$OUTPUT_FILE")"
echo "  Services web           : $(count "$WEBSERVERS")"
echo "  Findings web           : $(count "$WEBVULNS")"
echo "  Findings infra         : $(count "$INFRAVULNS")"
echo "  Dossier                : $OUT_DIR"
echo -e "${CYAN}------------------------------------------------------------${RESET}"
