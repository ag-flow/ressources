#!/bin/sh
#
# komodo-periphery — agent Komodo Periphery en service systemd sur la machine.
#
# RECETTE DE HOST : à poser sur une machine, pas dans un conteneur.
#
# POURQUOI CETTE FORME, alors qu'un template compose « komodo-periphery » existe
# déjà dans cette galerie : en conteneur, le répertoire de travail de l'agent ne
# peut pas être bind-monté (la liste blanche du portail n'autorise que
# /var/run/docker.sock, /var/log, /run/log/journal et /etc/machine-id), donc il
# vit dans un volume nommé et son chemin DIFFÈRE entre l'intérieur et
# l'extérieur du conteneur. Komodo écrit la stack puis lance `docker compose`
# contre le démon de l'hôte : un montage relatif (./conf:/etc/app) part au démon
# sous son chemin conteneur, que l'hôte ne connaît pas — Docker y crée un
# dossier vide et démarre le service avec un montage vide, sans erreur
# (moghtech/komodo#180). Installé ici, /etc/komodo est un vrai chemin de la
# machine : le démon et l'agent désignent les mêmes fichiers, et les stacks qui
# montent des fichiers du dépôt fonctionnent.
#
# Ce que le script fait, et pourquoi pas le `setup-periphery.py` officiel —
# qu'on pourrait pourtant piper depuis GitHub en une ligne :
#   - il n'active jamais le service au boot (il se contente de l'afficher en
#     note), ce qui donne une machine provisionnée dont l'agent ne revient pas
#     après un redémarrage ;
#   - il enchaîne `systemctl stop` et `chmod +x` en `os.popen(...)` sans
#     attendre la fin des commandes : le démarrage peut tomber sur un binaire
#     encore non exécutable ;
#   - il écrit la clef d'onboarding dans un fichier en 0644.
# Les trois comptent sur une machine administrée à distance, d'où cette
# réécriture — qui reste alignée sur ses chemins (/usr/local/bin/periphery,
# /etc/komodo/periphery.config.toml, /etc/systemd/system/periphery.service) pour
# qu'une machine installée à la main reste reconnaissable.
#
# Ré-exécutable sans effet : chaque étape détecte l'existant et sort en succès.
#
# Exécuté par le portail avec `sh`, pas `bash`, shebang ignoré (host_apply.py) —
# et sur Debian `sh` est dash. Rester en syntaxe POSIX : pas de `pipefail`, pas
# de tableaux, pas de `[[ ]]`, pas de substitution de processus.
#
# Usage :
#   install.sh --core-address https://komodo.interne
#   install.sh --core-address https://komodo.interne --connect-as host-test-106
#   install.sh                       # sans Core : serveur entrant sur 8120
#   install.sh --version latest --force-service-file

set -eu

# ─── Options ─────────────────────────────────────────────────────────────────
# Trois niveaux, du moins au plus prioritaire :
#   1. valeurs par défaut ci-dessous
#   2. variables d'environnement — préfixées RECIPE_OPT_* quand le portail les
#      injecte (host_apply.py les exporte ainsi), nues en lancement manuel
#   3. drapeaux de ligne de commande, pour un appel à la main
CORE_ADDRESS="${RECIPE_OPT_CORE_ADDRESS:-${CORE_ADDRESS:-}}"
CONNECT_AS="${RECIPE_OPT_CONNECT_AS:-${CONNECT_AS:-}}"
VERSION="${RECIPE_OPT_VERSION:-${VERSION:-v2.3.4}}"
ROOT_DIR="${RECIPE_OPT_ROOT_DIRECTORY:-${ROOT_DIRECTORY:-/etc/komodo}}"
SERVER_ENABLED="${RECIPE_OPT_SERVER_ENABLED:-${SERVER_ENABLED:-auto}}"
DISABLE_TERMINALS="${RECIPE_OPT_DISABLE_TERMINALS:-${DISABLE_TERMINALS:-false}}"
DISABLE_CONTAINER_TERMINALS="${RECIPE_OPT_DISABLE_CONTAINER_TERMINALS:-${DISABLE_CONTAINER_TERMINALS:-false}}"
TLS_SKIP="${RECIPE_OPT_TLS_INSECURE_SKIP_VERIFY:-${TLS_INSECURE_SKIP_VERIFY:-false}}"
FORCE_SERVICE_FILE="${RECIPE_OPT_FORCE_SERVICE_FILE:-${FORCE_SERVICE_FILE:-0}}"
# Secret, pas option : déclaré en `requires_secrets` dans recipe.meta.yaml, le
# portail l'injecte en variable d'environnement. Jamais de valeur par défaut, et
# jamais réaffiché — seule sa présence est journalisée.
ONBOARDING_KEY="${KOMODO_ONBOARDING_KEY:-}"

usage() {
    cat <<'USAGE'
Usage: install.sh [OPTIONS]

  --core-address URL    adresse de Komodo Core (mode sortant). Vide = l'agent
                        écoute sur 8120 et c'est Core qui vient à lui.
  --connect-as NOM      nom du Server dans Komodo (défaut : nom d'hôte)
  --version TAG         release Komodo, ex. v2.3.4 (défaut) ou 'latest'
  --root-directory DIR  répertoire de travail de l'agent (défaut /etc/komodo)
  --server-enabled V    auto (défaut) | true | false — serveur entrant 8120
  --disable-terminals          refuser les shells distants sur la machine
  --disable-container-terminals  refuser docker exec depuis Komodo
  --tls-insecure-skip-verify   accepter un certificat auto-signé sur Core
  --force-service-file  réécrire l'unité systemd même si elle existe
  -h, --help            cette aide

La clef d'onboarding se passe par la variable KOMODO_ONBOARDING_KEY (le portail
l'injecte depuis le secret komodo/onboarding_key) — jamais en argument, qui
resterait visible dans la liste des processus.
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --core-address)   CORE_ADDRESS="$2"; shift 2 ;;
        --connect-as)     CONNECT_AS="$2"; shift 2 ;;
        --version)        VERSION="$2"; shift 2 ;;
        --root-directory) ROOT_DIR="$2"; shift 2 ;;
        --server-enabled) SERVER_ENABLED="$2"; shift 2 ;;
        --disable-terminals)           DISABLE_TERMINALS=true; shift ;;
        --disable-container-terminals) DISABLE_CONTAINER_TERMINALS=true; shift ;;
        --tls-insecure-skip-verify)    TLS_SKIP=true; shift ;;
        --force-service-file)          FORCE_SERVICE_FILE=1; shift ;;
        -h|--help)        usage; exit 0 ;;
        *)                echo "option inconnue : $1" >&2; usage >&2; exit 2 ;;
    esac
done

BIN_PATH="/usr/local/bin/periphery"
CONFIG_PATH="${ROOT_DIR}/periphery.config.toml"
UNIT_PATH="/etc/systemd/system/periphery.service"
RELEASES="https://github.com/moghtech/komodo/releases/download"

step() { printf '\n\033[1;33m==> %s\033[0m\n' "$*"; }
fail() { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

# ─── Élévation de privilèges ─────────────────────────────────────────────────
# `sudo` peut manquer sur une Debian minimale exécutée en root : appeler la
# commande directement plutôt que d'échouer alors qu'on a déjà tous les droits.
if [ "$(id -u)" -eq 0 ]; then
    run_root() { "$@"; }
elif command -v sudo >/dev/null 2>&1; then
    run_root() { sudo "$@"; }
else
    fail "ni root ni sudo : impossible d'installer un service systemd"
fi

# ─── Préconditions — AVANT tout téléchargement ───────────────────────────────
step "Préconditions"

command -v systemctl >/dev/null 2>&1 || fail "systemctl absent : cette recette installe un service systemd."
[ -d /run/systemd/system ] || fail "systemd n'est pas le système d'init de cette machine (/run/systemd/system absent).
  L'agent peut alors tourner en conteneur : voir le template compose
  « komodo-periphery » de la même galerie, et ses limites."

case "$(uname -m)" in
    x86_64|amd64)  ASSET="periphery-x86_64" ;;
    aarch64|arm64) ASSET="periphery-aarch64" ;;
    *) fail "architecture $(uname -m) : Komodo ne publie que x86_64 et aarch64." ;;
esac

# L'agent n'a aucune utilité sans démon Docker joignable, et c'est vérifié ici
# plutôt qu'à la première commande venue de Core — un agent qui apparaît dans la
# console puis échoue sur tout est plus coûteux à diagnostiquer qu'un refus net.
[ -S /var/run/docker.sock ] || fail "/var/run/docker.sock absent : aucun démon Docker sur cette machine."
command -v docker >/dev/null 2>&1 || fail "la CLI docker est absente. L'agent n'appelle pas l'API : il exécute
  « docker ... » et « docker compose ... »."
# Le plugin compose v2 est une installation DISTINCTE de la CLI docker sur
# plusieurs distributions : sans lui, tout fonctionne SAUF les stacks — c'est-à-
# dire précisément ce pour quoi cette recette existe.
if ! docker compose version >/dev/null 2>&1; then
    fail "« docker compose » ne répond pas : le plugin compose v2 manque. C'est lui
  qui déploie les stacks, la raison d'être de cette installation sur l'hôte.
  Debian/Ubuntu : installer docker-compose-plugin."
fi

DISK_GB="$(df -BG --output=avail "$(dirname "$ROOT_DIR")" 2>/dev/null | tail -1 | tr -dc '0-9')"
[ -n "$DISK_GB" ] || DISK_GB=0
echo "  arch=$(uname -m) binaire=${ASSET} disque-libre=${DISK_GB}G (sur $(dirname "$ROOT_DIR"))"
# Les dépôts clonés et les contextes de build des stacks s'accumulent dans
# ${ROOT_DIR} : 5 Go est un plancher, pas un dimensionnement.
[ "$DISK_GB" -ge 5 ] || fail "5 Go libres au moins sont nécessaires pour ${ROOT_DIR} (dépôts et contextes
  de build des stacks) ; il en reste ${DISK_GB}."

case "$SERVER_ENABLED" in
    auto|true|false) ;;
    *) fail "--server-enabled attend auto, true ou false (reçu : ${SERVER_ENABLED})" ;;
esac

[ -n "$CONNECT_AS" ] || CONNECT_AS="$(uname -n)"

if [ -n "$CORE_ADDRESS" ]; then
    echo "  mode : sortant vers ${CORE_ADDRESS}, en tant que « ${CONNECT_AS} »"
else
    # Pas une erreur : c'est le mode d'origine de Komodo, et le seul possible
    # quand Core ne peut pas être joint depuis cette machine.
    echo "  mode : entrant (aucune adresse de Core) — l'agent écoutera sur 8120"
    [ "$SERVER_ENABLED" != "false" ] || fail "sans core_address, server_enabled=false laisse un agent injoignable des
  deux côtés. Renseigner core_address, ou laisser server_enabled à auto."
fi

if [ -n "$ONBOARDING_KEY" ]; then
    echo "  clef d'onboarding : fournie"
else
    # Avertissement et non refus : la clef ne sert qu'au premier contact d'un
    # Server inconnu de Core. Sur une machine réinstallée dont le Server existe
    # déjà, elle n'est jamais lue.
    echo "  clef d'onboarding : absente — à fournir si « ${CONNECT_AS} » n'existe pas encore dans Core" >&2
fi

# ─── Dépendances ─────────────────────────────────────────────────────────────
# INCONDITIONNEL, et pas dans la branche `else` d'un test : une machine qui a
# déjà curl mais pas git passerait le contrôle et casserait au premier dépôt
# cloné par Komodo, loin d'ici.
step "Dépendances"
MISSING=""
command -v curl >/dev/null 2>&1 || MISSING="${MISSING} curl"
command -v git  >/dev/null 2>&1 || MISSING="${MISSING} git"
if [ -n "$MISSING" ]; then
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive run_root apt-get update -qq
        # shellcheck disable=SC2086
        DEBIAN_FRONTEND=noninteractive run_root apt-get install -y -qq ca-certificates ${MISSING}
    elif command -v dnf >/dev/null 2>&1; then
        # shellcheck disable=SC2086
        run_root dnf install -y ca-certificates ${MISSING}
    else
        fail "ni apt-get ni dnf, et il manque :${MISSING}"
    fi
fi
echo "  curl, git, ca-certificates en place"

# ─── Version demandée ────────────────────────────────────────────────────────
if [ "$VERSION" = "latest" ]; then
    step "Résolution de la dernière release"
    VERSION="$(curl -fsSL --retry 3 https://api.github.com/repos/moghtech/komodo/releases/latest \
        | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
    [ -n "$VERSION" ] || fail "impossible de résoudre la dernière release Komodo. Épingler --version."
    echo "  ${VERSION}"
fi

# ─── Binaire ─────────────────────────────────────────────────────────────────
step "Binaire periphery (${VERSION})"
# Comparaison au binaire en place plutôt qu'à un fichier sentinelle : c'est
# l'état réel qui décide. Si la version du binaire ne porte pas le tag de la
# release, le téléchargement se refait à chaque passage — sans dégât, le
# remplacement étant atomique.
WANT="$(echo "$VERSION" | sed 's/^v//')"
HAVE=""
[ -x "$BIN_PATH" ] && HAVE="$("$BIN_PATH" --version 2>/dev/null | awk '{print $NF}')" || true
if [ "$HAVE" = "$WANT" ]; then
    echo "  déjà en ${WANT} — rien à télécharger"
else
    # Fichier temporaire dans le MÊME répertoire que la destination : le `mv`
    # final est alors un rename atomique, et non une copie qui laisserait une
    # fenêtre avec un binaire tronqué. `mv` sur un binaire en cours d'exécution
    # est sûr (l'inode survit tant que le process l'ouvre), là où un `curl -o`
    # direct échouerait en « Text file busy ».
    TMP_BIN="$(run_root mktemp /usr/local/bin/.periphery.XXXXXX)"
    URL="${RELEASES}/${VERSION}/${ASSET}"
    run_root curl -fL --retry 3 --max-time 300 -o "$TMP_BIN" "$URL" \
        || { run_root rm -f "$TMP_BIN"; fail "téléchargement impossible : ${URL}
  Vérifier que ce tag existe : https://github.com/moghtech/komodo/tags"; }
    run_root chmod 0755 "$TMP_BIN"
    run_root mv -f "$TMP_BIN" "$BIN_PATH"
    echo "  ${BIN_PATH} ← ${ASSET} ${VERSION}${HAVE:+ (remplace ${HAVE})}"
fi

# ─── Répertoire de travail ───────────────────────────────────────────────────
step "Répertoire de travail"
run_root mkdir -p "$ROOT_DIR/stacks" "$ROOT_DIR/repos" "$ROOT_DIR/builds" "$ROOT_DIR/keys"
# 0750 : les fichiers de stack contiennent régulièrement des mots de passe de
# service, et /etc/komodo/keys porte l'IDENTITÉ de l'agent.
run_root chmod 0750 "$ROOT_DIR" "$ROOT_DIR/keys"
echo "  ${ROOT_DIR} (stacks, repos, builds, keys)"

# ─── Configuration ───────────────────────────────────────────────────────────
# Régénérée à chaque passage, contrairement à l'installeur officiel qui ne
# touche jamais un fichier existant : ici les valeurs viennent des OPTIONS de la
# recette, et une option modifiée doit prendre effet. Conséquence assumée,
# annoncée dans l'en-tête du fichier : une retouche à la main est perdue au
# prochain passage.
step "Configuration"
TMP_CFG="$(run_root mktemp "${ROOT_DIR}/.periphery.config.XXXXXX")"
{
    echo '# periphery.config.toml — GÉNÉRÉ par la recette komodo-periphery.'
    echo '# Toute modification manuelle est écrasée au prochain passage de la recette :'
    echo "# passer par les options de la recette. Référence complète des champs :"
    echo '# https://github.com/moghtech/komodo/blob/main/config/periphery.config.toml'
    echo
    echo "root_directory = \"${ROOT_DIR}\""
    echo "connect_as = \"${CONNECT_AS}\""
    if [ -n "$CORE_ADDRESS" ]; then
        echo "core_address = \"${CORE_ADDRESS}\""
        [ "$TLS_SKIP" = "true" ] && echo "core_tls_insecure_skip_verify = true"
    fi
    # Écrit seulement s'il est explicite : laissé absent, Komodo applique sa
    # propre règle (coupé si core_address est défini, actif sinon), et on évite
    # de figer dans le fichier une valeur qu'on aurait déduite à sa place.
    [ "$SERVER_ENABLED" = "auto" ] || echo "server_enabled = ${SERVER_ENABLED}"
    echo "disable_terminals = ${DISABLE_TERMINALS}"
    echo "disable_container_terminals = ${DISABLE_CONTAINER_TERMINALS}"
    # Pas de `include_disk_mounts` ici : contrairement à la version
    # conteneurisée, l'agent voit les vrais systèmes de fichiers de la machine —
    # le filtre sur /etc/hostname n'aurait aucune raison d'être.
    [ -z "$ONBOARDING_KEY" ] || echo "onboarding_key = \"${ONBOARDING_KEY}\""
} | run_root tee "$TMP_CFG" >/dev/null
# 0600 AVANT la mise en place : le fichier porte la clef d'onboarding, et un
# chmod après coup laisserait une fenêtre où il est lisible par tous.
run_root chmod 0600 "$TMP_CFG"
run_root mv -f "$TMP_CFG" "$CONFIG_PATH"
echo "  ${CONFIG_PATH} (0600)"

# ─── Unité systemd ───────────────────────────────────────────────────────────
step "Unité systemd"
if [ -f "$UNIT_PATH" ] && [ "$FORCE_SERVICE_FILE" != "1" ]; then
    # Volontaire : une unité en place a pu être adaptée à la main (User=,
    # limites, dépendances). L'écraser en silence casserait cette adaptation.
    echo "  ${UNIT_PATH} existe déjà — laissée telle quelle (force_service_file=1 pour la réécrire)"
else
    TMP_UNIT="$(run_root mktemp /etc/systemd/system/.periphery.service.XXXXXX)"
    {
        echo '[Unit]'
        echo 'Description=Komodo Periphery — agent piloté par Komodo Core'
        echo 'Documentation=https://komo.do'
        # L'agent exécute `docker` : démarré avant le démon, il passerait ses
        # premières minutes à rapporter une machine sans conteneurs.
        echo 'After=network-online.target docker.service'
        echo 'Wants=network-online.target'
        echo
        echo '[Service]'
        echo 'Type=simple'
        # Komodo appelle git, qui lit $HOME pour sa configuration et ses
        # identifiants ; sans HOME, le clonage d'un dépôt privé échoue.
        echo 'Environment=HOME=/root'
        echo "ExecStart=${BIN_PATH} --config-path ${CONFIG_PATH}"
        # `always` et non `on-failure` : un agent qui s'arrête proprement est un
        # agent qui a disparu de la console. Mieux vaut le relancer.
        echo 'Restart=always'
        echo 'RestartSec=5'
        echo 'TimeoutStartSec=0'
        echo
        echo '[Install]'
        echo 'WantedBy=multi-user.target'
    } | run_root tee "$TMP_UNIT" >/dev/null
    run_root chmod 0644 "$TMP_UNIT"
    run_root mv -f "$TMP_UNIT" "$UNIT_PATH"
    echo "  ${UNIT_PATH} écrite"
fi

run_root systemctl daemon-reload

# ─── Démarrage ───────────────────────────────────────────────────────────────
step "Démarrage"
# `enable` autant que `restart` : sans lui, l'agent ne revient pas après un
# redémarrage de la machine, et c'est exactement ce que l'installeur officiel
# laisse à la charge de l'administrateur.
run_root systemctl enable periphery >/dev/null 2>&1 || fail "systemctl enable periphery a échoué"
# `restart` et non `start` : à un deuxième passage le service tourne déjà, avec
# l'ancien binaire et l'ancienne configuration.
run_root systemctl restart periphery

# Attente bornée : le portail exécute ce script dans une session SSH, une
# boucle sans limite y resterait suspendue.
i=0
while [ "$i" -lt 15 ]; do
    if run_root systemctl is-active --quiet periphery; then break; fi
    sleep 1
    i=$((i + 1))
done

if ! run_root systemctl is-active --quiet periphery; then
    echo "--- journalctl -u periphery (20 dernières lignes) ---" >&2
    run_root journalctl -u periphery -n 20 --no-pager >&2 || true
    fail "le service periphery ne tient pas. Les lignes ci-dessus en donnent la cause."
fi

# ─── Résumé ──────────────────────────────────────────────────────────────────
cat <<DONE

Agent Komodo Periphery en service.

  Version        : ${VERSION}
  Server         : ${CONNECT_AS}
  Configuration  : ${CONFIG_PATH}
  Travail        : ${ROOT_DIR}
  Journal        : journalctl -u periphery -f
DONE

if [ -n "$CORE_ADDRESS" ]; then
    cat <<DONE
  Core           : ${CORE_ADDRESS} (connexion sortante — aucun port à ouvrir)
DONE
else
    cat <<DONE
  Core           : aucun — l'agent écoute sur 8120 et attend que Core vienne.
                   Ouvrir ce port vers Core uniquement : le pare-feu n'est pas
                   touché par cette recette.
DONE
fi

cat <<DONE

  Les stacks Komodo peuvent monter des fichiers du dépôt : ${ROOT_DIR} est un
  chemin réel de cette machine, donc le démon Docker et l'agent y désignent les
  mêmes fichiers. C'est ce que la version conteneurisée ne peut pas garantir.

  ${ROOT_DIR}/keys porte l'IDENTITÉ de l'agent. Le perdre, c'est un nouveau
  Server à ré-onboarder dans Core.

DONE
