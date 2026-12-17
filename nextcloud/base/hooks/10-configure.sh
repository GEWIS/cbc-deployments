#!/bin/sh
# Runs on every container start, after install/upgrade, via the image's
# /docker-entrypoint-hooks.d/before-starting hook folder. The entrypoint executes it
# through `su -p www-data`, so occ runs as the right user and the env is preserved.
# Must be named *.sh and be executable (see defaultMode in deployment.yaml).
# Shipped via configMapGenerator: editing this file changes the ConfigMap name hash,
# which rolls the Deployment so the hook actually re-runs.
set -eu

occ() { php -f /var/www/html/occ "$@"; }

if ! occ status | grep -q 'installed: true'; then
  echo '==> not installed yet, skipping configuration hook'
  exit 0
fi

# A newer geprint copied in by the geprint-app init container leaves Nextcloud asking for
# an upgrade; the entrypoint only upgrades when Nextcloud itself changes.
if occ status | grep -q 'needsDbUpgrade: true'; then
  occ upgrade
fi

# The entrypoint only sets trusted domains right after a fresh install; keep them
# in sync on every start so env changes (or an interrupted install) are applied.
i=1
for domain in ${NEXTCLOUD_TRUSTED_DOMAINS:-}; do
  occ config:system:set trusted_domains "$i" --value="$domain"
  i=$((i + 1))
done

# Keep every app store app on its newest release for this Nextcloud version.
occ app:update --all

occ config:system:set default_phone_region --value=NL
occ config:system:set maintenance_window_start --type=integer --value=1
occ config:app:set files default_quota --value='1 GB'

# No example files for new users.
occ config:system:set skeletondirectory --value=''
occ config:system:set templatedirectory --value=''

occ app:install richdocuments || occ app:enable richdocuments
occ config:app:set richdocuments wopi_allowlist --value='10.0.0.0/8'

i=0
until occ richdocuments:activate-config --wopi-url='http://collabora:9980' --callback-url='http://nextcloud'; do
  i=$((i + 1))
  if [ "$i" -ge 12 ]; then
    echo '==> Collabora unreachable, Nextcloud Office stays unavailable until the next discovery fetch'
    break
  fi
  sleep 5
done

occ app:install forms || occ app:enable forms

# Print from Files: the geprint app pushes PDFs to GEPRINT at GEPRINT_URL, which the pod
# resolves to the NetBird proxy inside the cluster (hostAliases). Only in overlays that set
# GEPRINT_URL (test).
if [ -n "${GEPRINT_URL:-}" ]; then
  occ app:enable geprint
  occ config:app:set geprint geprint_url --value="$GEPRINT_URL"
else
  occ app:disable geprint
fi

# Team folders; scripts/team-folders.sh creates one per FILES-datas-<share> group pair.
occ app:install groupfolders || occ app:enable groupfolders
# Quota for team folders left on "Default" (all new ones); resolved on read, so changing
# it applies to every such folder. Per-folder overrides in the admin UI still win.
occ config:system:set groupfolders.quota.default --type=integer --value=2147483648 # 2 GiB

# Sharing (Administration settings > Sharing). Team folders stay the main way to share;
# only members of the Keycloak group "Nextcloud - Share permissions" may create shares
# (anyone can receive them). They share from the team folders, where
# scripts/team-folders.sh gives that group read and share.
# No --type: occ keeps a key's stored type (keys saved from the admin UI are "mixed")
# and would otherwise prompt to change it, which aborts here without a TTY. 'yes'/'no'
# reads correctly whether the key is a 'yes'/'no' string or a boolean.
occ config:app:set core shareapi_enabled --value=yes
occ config:app:set core shareapi_allow_resharing --value=no
occ config:app:set core shareapi_allow_group_sharing --value=no
occ config:app:set core shareapi_only_share_with_group_members --value=no
occ config:app:set core shareapi_allow_view_without_download --value=yes
occ config:app:set core shareapi_allow_links --value=yes
occ config:app:set core shareapi_allow_public_upload --value=no
occ config:app:set core shareapi_allow_federation_on_public_shares --value=no
occ config:app:set core shareapi_enable_link_password_by_default --value=no
occ config:app:set core shareapi_enforce_links_password --value=no
occ config:app:set core shareapi_allow_links_exclude_groups --value='[]'
occ config:app:set core shareapi_allow_custom_tokens --value=yes
occ config:app:set core shareapi_exclude_groups --value=allow
occ config:app:set core shareapi_exclude_groups_list --value='["Nextcloud - Share permissions"]'
occ config:app:set core shareapi_default_internal_expire_date --value=no
occ config:app:set core shareapi_default_remote_expire_date --value=no
occ config:app:set core shareapi_default_expire_date --value=no
occ config:app:set richdocuments doc_format --value=ooxml
occ config:system:set defaultapp --value=files
# Only files, team folders, sharing, Office (richdocuments), PDF viewer, Text, Forms and
# Photos are used.
# Disable the default apps outside that (circles = Teams). Already disabled apps are
# skipped, so this is safe on every start.
occ app:disable \
  app_api \
  circles \
  comments \
  contactsinteraction \
  dashboard \
  federation \
  files_reminders \
  firstrunwizard \
  nextcloud_announcements \
  privacy \
  recommendations \
  related_resources \
  support \
  survey_client \
  systemtags \
  updatenotification \
  user_status \
  weather_status \
  webhook_listeners
occ config:system:set config_preset --type=integer --value=3

# Theming. Every theming:config call bumps the theme cache buster, which makes browsers
# download the theme again, so values are only written when they differ.
theme() {
  [ "$(occ config:app:get theming "$1" 2>/dev/null)" = "$2" ] || occ theming:config "$1" "$2"
}
theme name "$THEMING_NAME"
theme slogan 'The GEWIS Cloud Environment'
theme url "${OVERWRITECLIURL%/}/"
theme primary_color "$THEMING_COLOR"
theme background_color "$THEMING_COLOR"
# A plain background colour instead of an image.
[ "$(occ config:app:get theming backgroundMime 2>/dev/null)" = backgroundColor ] ||
  occ theming:config background backgroundColor
occ config:app:set theming disable-user-theming --type=boolean --value=true

# Images come from base/theming via the nextcloud-theming ConfigMap mounted at /theming.
# Re-uploaded only when the file changes; its checksum is kept in our own app config key.
theme_image() {
  sum=$(sha256sum "$2" | cut -d' ' -f1)
  [ "$(occ config:app:get cbc_deployment "theming_$1_sha256" 2>/dev/null)" = "$sum" ] && return 0
  occ theming:config "$1" "$2"
  occ config:app:set cbc_deployment "theming_$1_sha256" --value="$sum"
}
theme_image logo /theming/logo.png
theme_image logoheader /theming/logo.png

if [ -z "${OIDC_CLIENT_SECRET:-}" ] || [ "${OIDC_CLIENT_SECRET}" = 'REPLACE_ME' ]; then
  echo '==> OIDC_CLIENT_SECRET unset, skipping user_oidc configuration'
  exit 0
fi

occ app:install user_oidc || occ app:enable user_oidc

# Idempotent upsert; re-running also flushes the provider JWKS cache.
# --clientsecret-env keeps the secret out of the process list.
# Only the FILES-datas-<share>-RO/-RW permission groups (they drive the team folders) and
# "Nextcloud - Share permissions" (the only group that may create shares) are synced;
# with the login restriction, users without any of them cannot log in.
occ user_oidc:provider GEWIS \
  --clientid="$OIDC_CLIENT_ID" \
  --clientsecret-env='OIDC_CLIENT_SECRET' \
  --discoveryuri='https://auth.gewis.nl/realms/GEWISWG/.well-known/openid-configuration' \
  --scope='openid profile email' \
  --mapping-uid='preferred_username' \
  --mapping-email='email' \
  --mapping-display-name='name' \
  --mapping-groups='groups' \
  --group-provisioning=1 \
  --group-whitelist-regex='/^(FILES-datas-.+-R[OW]|Nextcloud - Share permissions)$/' \
  --group-restrict-login-to-whitelist=1 \
  --unique-uid=0 \
  --check-bearer=0

# Single backend -> send users straight to Keycloak.
# Break-glass local login stays reachable at /login?direct=1.
occ config:app:set --type=string --value=0 user_oidc allow_multiple_user_backends

occ db:add-missing-indices
