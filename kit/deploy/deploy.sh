#!/usr/bin/env bash
# Script unique du kit TaskD. Trois modes :
#   deploy.sh check                 contrôle tous les prérequis du dépôt et liste chaque écart avec sa correction
#   deploy.sh export <dev|prod>     affiche les valeurs validées (utilisé par le pipeline)
#   deploy.sh remote <env> <tag>    lancé sur le serveur par le pipeline (ne le lancez pas à la main)
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"

fail() {
  echo "ERREUR : $1" >&2
  exit 1
}

# ---------------------------------------------------------------------------
# 1. deploy.env : lecture, format, plages et bloc de ports du groupe
# ---------------------------------------------------------------------------
declare -A VALUES=()
ENV_ERRORS=()

read_deploy_env() {
  local file="${DEPLOY_ENV_FILE:-$SCRIPT_DIR/deploy.env}" line key value
  [[ -f "$file" ]] || { ENV_ERRORS+=("deploy/deploy.env est introuvable"); return; }

  VALUES=([APP_PORT]=3000 [HEALTH_PATH]=/health [MIGRATE_CMD]="")
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    if [[ "$line" =~ ^[[:space:]]*$ ]] || [[ "$line" =~ ^[[:space:]]*# ]]; then
      continue
    fi
    if ! [[ "$line" =~ ^[[:space:]]*([A-Z_]+)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
      ENV_ERRORS+=("deploy.env : ligne invalide : $line"); continue
    fi
    key="${BASH_REMATCH[1]}"
    value="$(printf '%s' "${BASH_REMATCH[2]}" | sed 's/[[:space:]]*$//')"
    case "$key" in
      GROUPE | COMPONENT | PORT_DEV | PORT_PROD | APP_PORT | HEALTH_PATH | MIGRATE_CMD) VALUES["$key"]="$value" ;;
      *) ENV_ERRORS+=("deploy.env : variable inconnue : $key") ;;
    esac
  done < "$file"

  for key in GROUPE COMPONENT PORT_DEV PORT_PROD; do
    [[ -n "${VALUES[$key]:-}" ]] || ENV_ERRORS+=("deploy.env : $key est vide")
  done
  [[ ${#ENV_ERRORS[@]} -eq 0 ]] || return 0

  [[ "${VALUES[GROUPE]}" =~ ^groupe-[0-9]+$ ]] \
    || ENV_ERRORS+=("deploy.env : GROUPE doit ressembler à groupe-2 (valeur lue : ${VALUES[GROUPE]})")
  [[ "${VALUES[COMPONENT]}" =~ ^(frontend|backend)$ ]] \
    || ENV_ERRORS+=("deploy.env : COMPONENT doit valoir frontend ou backend (valeur lue : ${VALUES[COMPONENT]})")
  for key in PORT_DEV PORT_PROD; do
    [[ "${VALUES[$key]}" =~ ^(300[0-9]|301[0-5])$ ]] \
      || ENV_ERRORS+=("deploy.env : $key doit être un entier entre 3000 et 3015 (valeur lue : ${VALUES[$key]})")
  done
  [[ "${VALUES[APP_PORT]}" =~ ^[0-9]{4,5}$ ]] \
    || ENV_ERRORS+=("deploy.env : APP_PORT doit être un numéro de port (valeur lue : ${VALUES[APP_PORT]})")
  [[ "${VALUES[HEALTH_PATH]}" =~ ^/[A-Za-z0-9/_.-]*$ ]] \
    || ENV_ERRORS+=("deploy.env : HEALTH_PATH doit commencer par / (valeur lue : ${VALUES[HEALTH_PATH]})")
  [[ "${VALUES[MIGRATE_CMD]}" =~ ^[A-Za-z0-9\ ._:/=-]*$ ]] \
    || ENV_ERRORS+=("deploy.env : MIGRATE_CMD contient un caractère non autorisé (lettres, chiffres, espace et . _ : / = - seulement)")
  [[ -z "${VALUES[MIGRATE_CMD]}" || "${VALUES[COMPONENT]}" == "backend" ]] \
    || ENV_ERRORS+=("deploy.env : MIGRATE_CMD n'a de sens que pour un backend")
  [[ ${#ENV_ERRORS[@]} -eq 0 ]] || return 0

  # Le bloc de 4 ports attribué à l'équipe (registre de l'équipe de guidage) commence à B = 3000, 3004, 3008 ou 3012 :
  # frontend dev B, backend dev B+1, frontend prod B+2, backend prod B+3.
  local dev="${VALUES[PORT_DEV]}" prod="${VALUES[PORT_PROD]}" offset=0
  [[ "${VALUES[COMPONENT]}" == "backend" ]] && offset=1
  if (( (dev - 3000) % 4 != offset )) || (( prod != dev + 2 )); then
    if [[ "${VALUES[COMPONENT]}" == "frontend" ]]; then
      ENV_ERRORS+=("deploy.env : un frontend utilise B (dev) et B+2 (prod) avec B = 3000, 3004, 3008 ou 3012 (lu : $dev et $prod)")
    else
      ENV_ERRORS+=("deploy.env : un backend utilise B+1 (dev) et B+3 (prod) avec B = 3000, 3004, 3008 ou 3012, soit 3001/3003, 3005/3007, 3009/3011 ou 3013/3015 (lu : $dev et $prod)")
    fi
  fi
}

require_deploy_env() {
  read_deploy_env
  if [[ ${#ENV_ERRORS[@]} -gt 0 ]]; then
    printf 'ERREUR : %s\n' "${ENV_ERRORS[@]}" >&2
    exit 1
  fi
}

# ---------------------------------------------------------------------------
# 2. Mode check : tous les prérequis, un message par écart
# ---------------------------------------------------------------------------
PROBLEMS=()
WARNINGS=()
problem() { PROBLEMS+=("$1"); }
warn() { WARNINGS+=("$1"); }

package_json_value() {
  # $1 : expression JavaScript sur l'objet p (package.json)
  node -e "const p=JSON.parse(require('fs').readFileSync('package.json','utf8'));const v=($1);process.stdout.write(v===undefined||v===null?'':String(v));" 2> /dev/null
}

check_package() {
  if [[ ! -f package.json ]]; then problem "package.json est absent à la racine du dépôt"; return; fi
  command -v node > /dev/null 2>&1 || { problem "node est introuvable : installez Node (version du fichier .nvmrc)"; return; }

  local script
  for script in lint typecheck test:coverage build; do
    [[ -n "$(package_json_value "p.scripts&&p.scripts['$script']")" ]] \
      || problem "script \"$script\" absent de package.json → ajoutez-le (ex. \"lint\": \"eslint .\", \"typecheck\": \"tsc --noEmit\", \"test:coverage\": \"jest --coverage\", \"build\": ...)"
  done

  [[ "$(package_json_value "p.packageManager")" == pnpm@* ]] \
    || problem "package.json doit contenir \"packageManager\": \"pnpm@x.y.z\" → lancez : corepack use pnpm@latest"
  [[ -f pnpm-lock.yaml ]] || problem "pnpm-lock.yaml est absent → lancez : pnpm install"
  [[ ! -f package-lock.json && ! -f yarn.lock ]] \
    || problem "package-lock.json ou yarn.lock présent → supprimez-le, le kit utilise pnpm seulement"
  [[ -f .nvmrc ]] || problem ".nvmrc est absent → créez-le avec la version de Node (ex. 24.13.0)"
  [[ -f .env.example ]] || problem ".env.example est absent → listez les variables attendues, sans valeur réelle"
}

check_component() {
  local component="${VALUES[COMPONENT]}"
  if [[ ! -f "deploy/docker/Dockerfile.$component" ]]; then
    problem "deploy/docker/Dockerfile.$component est absent → recopiez le dossier deploy/ du kit"
  fi

  if [[ "$component" == "frontend" ]]; then
    grep -q -E "output[\"']?[[:space:]]*:[[:space:]]*[\"']standalone[\"']" next.config.* 2> /dev/null \
      || problem "next.config doit contenir output: \"standalone\" → ajoutez cette option (nécessaire à l'image Docker)"
  fi

  # Route de santé : contrôle indicatif, la vraie preuve est le test de santé au déploiement.
  if [[ -z "$(grep -R -l -i -E 'health' src app 2> /dev/null || true)" ]]; then
    warn "aucune route de santé trouvée dans src/ ou app/ → créez une route qui répond 200 sur ${VALUES[HEALTH_PATH]} sans authentification"
  fi
}

check_conventions() {
  local compose="deploy/compose.yml"
  [[ -f "$compose" ]] || { problem "deploy/compose.yml est absent → recopiez le dossier deploy/ du kit"; return; }

  if grep -n -E -- '^[[:space:]]*container_name:' "$compose" > /dev/null; then
    problem "container_name est interdit dans deploy/compose.yml"
  fi

  local db_ports db_profile
  db_ports="$(awk '
    /^  [A-Za-z0-9_-]+:[[:space:]]*$/ { in_db = ($0 ~ /^  db:/) }
    in_db && /^[[:space:]]+ports:/ { print "found" }
  ' "$compose")"
  [[ -z "$db_ports" ]] || problem "le service db ne doit publier aucun port (retirez la section ports du service db)"

  db_profile="$(awk '
    /^  [A-Za-z0-9_-]+:[[:space:]]*$/ { in_db = ($0 ~ /^  db:/) }
    in_db && /^[[:space:]]+-[[:space:]]+db[[:space:]]*$/ { print "found" }
  ' "$compose")"
  [[ -n "$db_profile" ]] || problem "le service db doit appartenir au profil db"

  local secret_pattern='-----BEGIN (RSA |EC |OPENSSH |DSA )?PRIVATE KEY-----|gh[pousr]_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}'
  if grep -R -n -I -E \
    --exclude-dir=.git --exclude-dir=node_modules --exclude-dir=dist --exclude-dir=.next --exclude-dir=coverage \
    --exclude=deploy.sh --exclude='*.md' -- "$secret_pattern" . > /dev/null 2>&1; then
    problem "un secret ou une clé privée semble présent dans le dépôt → supprimez-le et révoquez-le (grep -R 'PRIVATE KEY' .)"
  fi

  local tracked_env
  tracked_env="$(git ls-files 2> /dev/null | grep -E '(^|/)\.env($|\.)' | grep -v -E '\.example$' || true)"
  [[ -z "$tracked_env" ]] || problem "un fichier .env est suivi par Git ($tracked_env) → git rm --cached <fichier> et ajoutez-le à .gitignore"
}

# Tests unitaires obligatoires, conventions de l'activité :
#   - au moins un fichier *.test.ts(x) ou *.spec.ts(x) (les *.e2e-spec.ts sont ignorés)
#   - describe de premier niveau préfixé par l'identifiant de la user story (ex. US-12)
#   - titre de chaque test : "Given ..., When ..., Then ..." (en anglais)
#   - un seul expect par test ; corps en trois blocs séparés par une ligne vide
#   - ni .only ni .skip ni .todo
#   - seuils de couverture configurés
check_tests() {
  local files=()
  while IFS= read -r f; do files+=("$f"); done < <(
    find . \( -name node_modules -o -name dist -o -name .next -o -name coverage -o -name .git \) -prune -o \
      -type f \( -name '*.test.ts' -o -name '*.test.tsx' -o -name '*.spec.ts' -o -name '*.spec.tsx' \) \
      ! -name '*.e2e-spec.ts' -print | sort)
  if [[ ${#files[@]} -eq 0 ]]; then
    problem "aucun test unitaire trouvé (*.test.ts ou *.spec.ts) : les tests unitaires sont obligatoires"
  else
    local report
    report="$(awk -v sq="'" '
      function report(msg) { printf "%s:%d: %s\n", FILENAME, FNR, msg }
      function title_of(line,   p, q, rest, e) {
        p = index(line, "(")
        q = substr(line, p + 1, 1)
        if (q != "\"" && q != sq && q != "`") return ""
        rest = substr(line, p + 2)
        e = index(rest, q)
        if (e == 0) return ""
        return substr(rest, 1, e - 1)
      }
      function end_test() {
        if (in_test) {
          if (expects != 1)
            report("un test doit contenir exactement un expect (trouvé : " expects ") : " title)
          if (blanks != 2)
            report("le corps doit avoir 3 blocs Given/When/Then séparés par une ligne vide (trouvé : " blanks + 1 " bloc(s)) : " title)
        }
        in_test = 0
      }
      FNR == 1 { in_test = 0 }
      {
        line = $0
        if (line ~ /(it|test|describe)\.(only|skip|todo)\(/) report("interdit : .only, .skip ou .todo")

        if (in_test) {
          if (substr(line, 1, length(indent) + 3) == indent "});") { end_test(); next }
          if (line ~ /^[[:space:]]*$/) blanks++
          n = gsub(/expect\(/, "&", line); expects += n
          next
        }

        if (line ~ /^describe\(/) {
          t = title_of(line)
          if (t !~ /^[A-Z]+-[0-9]+/)
            report("le describe doit commencer par l identifiant de la user story (ex. US-12) : " t)
          next
        }

        if (line ~ /^[[:space:]]+(it|test)\(/) {
          title = title_of(line)
          if (title !~ /^Given .+, When .+, Then .+/)
            report("titre attendu \"Given ..., When ..., Then ...\" : " title)
          match(line, /^[[:space:]]*/); indent = substr(line, 1, RLENGTH)
          in_test = 1; expects = 0; blanks = 0
        }
      }
      END { if (in_test) end_test() }
    ' "${files[@]}")"
    [[ -z "$report" ]] || problem "les tests ne respectent pas les conventions :"$'\n'"$report"
  fi

  if ! grep -q -E 'coverageThreshold|thresholds' package.json jest.config.* vitest.config.* 2> /dev/null; then
    problem "aucun seuil de couverture configuré → ajoutez 80 % lignes, 75 % branches, 80 % fonctions (voir README)"
  fi
}

run_check() {
  cd "$ROOT_DIR"
  read_deploy_env
  if [[ ${#ENV_ERRORS[@]} -gt 0 ]]; then
    printf 'ERREUR : %s\n' "${ENV_ERRORS[@]}" >&2
    exit 1
  fi
  echo "OK deploy.env (${VALUES[GROUPE]}, ${VALUES[COMPONENT]}, dev ${VALUES[PORT_DEV]}, prod ${VALUES[PORT_PROD]})"

  check_package
  check_component
  check_conventions
  check_tests

  local w p
  for w in "${WARNINGS[@]+"${WARNINGS[@]}"}"; do echo "AVERTISSEMENT : $w" >&2; done
  if [[ ${#PROBLEMS[@]} -gt 0 ]]; then
    for p in "${PROBLEMS[@]}"; do echo "ERREUR : $p" >&2; done
    echo "${#PROBLEMS[@]} écart(s) à corriger." >&2
    exit 1
  fi
  echo "OK tous les prérequis sont respectés"
}

# ---------------------------------------------------------------------------
# 3. Mode export : valeurs calculées pour le pipeline
# ---------------------------------------------------------------------------
run_export() {
  local target_env="${1:-}"
  [[ "$target_env" == "dev" || "$target_env" == "prod" ]] || fail "usage : deploy.sh export <dev|prod>"
  require_deploy_env
  local port peer
  if [[ "$target_env" == "prod" ]]; then port="${VALUES[PORT_PROD]}"; else port="${VALUES[PORT_DEV]}"; fi
  # Port du composant voisin du même environnement (backend = frontend + 1).
  if [[ "${VALUES[COMPONENT]}" == "frontend" ]]; then peer=$((port + 1)); else peer=$((port - 1)); fi
  printf '%s=%s\n' \
    GROUPE "${VALUES[GROUPE]}" COMPONENT "${VALUES[COMPONENT]}" TARGET_ENV "$target_env" \
    HOST_PORT "$port" PEER_PORT "$peer" APP_PORT "${VALUES[APP_PORT]}" HEALTH_PATH "${VALUES[HEALTH_PATH]}" \
    PROJECT "${VALUES[GROUPE]}-${VALUES[COMPONENT]}-${target_env}" \
    REMOTE_DIR "${VALUES[GROUPE]}/${VALUES[COMPONENT]}/${target_env}"
}

# ---------------------------------------------------------------------------
# 4. Mode remote : lancé sur le serveur par le pipeline
# ---------------------------------------------------------------------------
backup_database() {
  local backup_dir="$SCRIPT_DIR/backups" stamp file
  stamp="$(date +%Y%m%d-%H%M%S)"
  file="$backup_dir/${1}-${stamp}.sql.gz"
  mkdir -p "$backup_dir"; chmod 700 "$backup_dir"

  if ! "${compose[@]}" ps --status running --services 2> /dev/null | grep -qx db; then
    echo "Pas de base en cours d'exécution (premier déploiement) : aucune sauvegarde"
    return
  fi
  # shellcheck disable=SC2016
  "${compose[@]}" exec -T db sh -c 'pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB"' | gzip > "$file" || true
  if [[ "$(gzip -dc "$file" 2> /dev/null | wc -c)" -lt 100 ]]; then
    rm -f "$file"
    fail "la sauvegarde de la base est vide ou a échoué : déploiement de prod annulé"
  fi
  chmod 600 "$file"
  echo "Sauvegarde : $file"
  # Garde les 7 sauvegardes les plus récentes.
  find "$backup_dir" -maxdepth 1 -name '*.sql.gz' -type f | sort -r | tail -n +8 | while IFS= read -r old; do rm -f "$old"; done
}

run_remote() {
  [[ $# -eq 2 ]] || fail "usage : deploy.sh remote <env> <tag-image>"
  local target_env="$1" image_tag="$2"
  [[ "$target_env" == "dev" || "$target_env" == "prod" ]] || fail "environnement invalide"
  require_deploy_env

  local component="${VALUES[COMPONENT]}" project host_port
  project="${VALUES[GROUPE]}-${component}-${target_env}"
  if [[ "$target_env" == "prod" ]]; then host_port="${VALUES[PORT_PROD]}"; else host_port="${VALUES[PORT_DEV]}"; fi
  local previous_file="$SCRIPT_DIR/.previous-tag"
  local image_repo="${image_tag%%:*}"
  [[ "$image_tag" == "${image_repo}:"* ]] || fail "le tag de l'image est manquant"

  local previous_tag=""
  [[ -f "$previous_file" ]] && previous_tag="$(cat "$previous_file")"

  export IMAGE_TAG="$image_tag" HOST_PORT="$host_port" APP_PORT="${VALUES[APP_PORT]}" HEALTH_PATH="${VALUES[HEALTH_PATH]}"
  compose=(docker compose --project-directory "$SCRIPT_DIR" --file "$SCRIPT_DIR/compose.yml" --project-name "$project")
  if [[ "$component" == "backend" ]]; then
    compose+=(--profile db)
    grep -q -E '^POSTGRES_PASSWORD=.+' "$SCRIPT_DIR/.env" || fail "POSTGRES_PASSWORD absent du fichier .env distant"
  fi

  rollback() {
    echo "Retour arrière vers l'image précédente" >&2
    if [[ -n "$previous_tag" && "$previous_tag" != "$image_tag" ]]; then
      IMAGE_TAG="$previous_tag" "${compose[@]}" up -d --wait --remove-orphans || true
    else
      echo "Aucune image précédente : rien à restaurer" >&2
    fi
  }

  if [[ "$component" == "backend" ]]; then
    [[ "$target_env" != "prod" ]] || backup_database "$project"
    "${compose[@]}" up -d --wait db || fail "la base ne démarre pas"
    if [[ -n "${VALUES[MIGRATE_CMD]}" ]]; then
      echo "Migrations : ${VALUES[MIGRATE_CMD]}"
      # shellcheck disable=SC2086
      if ! "${compose[@]}" run --rm --no-deps app ${VALUES[MIGRATE_CMD]}; then
        echo "La migration a échoué : l'application précédente reste en place. Sauvegardes : $SCRIPT_DIR/backups" >&2
        exit 1
      fi
    fi
  fi

  if ! "${compose[@]}" up -d --wait --remove-orphans; then
    rollback
    exit 1
  fi

  local healthy=false
  for _ in {1..10}; do
    if curl -fsS --max-time 3 "http://127.0.0.1:${host_port}${VALUES[HEALTH_PATH]}" > /dev/null 2>&1 \
      || wget -q -O /dev/null "http://127.0.0.1:${host_port}${VALUES[HEALTH_PATH]}" 2> /dev/null; then
      healthy=true
      break
    fi
    sleep 3
  done
  if [[ "$healthy" != true ]]; then
    echo "${VALUES[HEALTH_PATH]} ne répond pas sur le port ${host_port}" >&2
    rollback
    exit 1
  fi

  printf '%s\n' "$image_tag" > "$previous_file"

  # Garde les 3 images les plus récentes du dépôt.
  docker image ls --format '{{.CreatedAt}}\t{{.Repository}}:{{.Tag}}' --filter "reference=${image_repo}:*" \
    | sort -r | tail -n +4 | cut -f2- \
    | while IFS= read -r old; do [[ -n "$old" ]] && docker image rm "$old" > /dev/null 2>&1 || true; done

  echo "Déploiement de ${project} (${target_env}) en bonne santé"
}

case "${1:-}" in
  check) run_check ;;
  export) shift; run_export "$@" ;;
  remote) shift; run_remote "$@" ;;
  *) fail "usage : deploy.sh check | export <dev|prod> | remote <env> <tag>" ;;
esac
