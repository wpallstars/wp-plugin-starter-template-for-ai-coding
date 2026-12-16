#!/usr/bin/env bash
# Check a version of the plugin before it is released on GitHub or
# submitted to WordPress.org. Changes nothing: it builds both zips into a
# temporary folder (scripts/build-release.sh) and reads them and the Git ref.
#
# Errors stop a release. Warnings need a look and a decision; most matter only
# for WordPress.org. Notes are for information.
#
# Usage: scripts/preflight-release.sh [--ref REF] [--from DIR] [--offline] [--strict] [--no-docker]
#   --ref REF    Commit, branch or tag to check (default: HEAD).
#   --from DIR   Starter checkout for the core comparison (sync-core.sh defaults otherwise).
#   --offline    Skip checks that ask WordPress.org (latest WordPress version,
#                slug, contributor profiles).
#   --strict     Fail on warnings too (use before a WordPress.org submission).
#   --no-docker  Lint PHP with the local php instead of PHP 7.4 in Docker.
#
# Exit status: 0 when there are no errors (and, with --strict, no warnings).
# Plugin Check runs separately: scripts/plugin-check.sh.

# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Additional terms (GPL-3.0 section 7(b)): ATTRIBUTION.txt
# Provenance: wpas-e4502af0f07e8a92. Copies, even of part, keep these lines.

set -euo pipefail

readonly UPDATER_HEADERS='GitHub Plugin URI|Primary Branch|Release Asset|Update URI'
# Development files that must never be in a release zip (paths inside the slug folder).
readonly DEV_FILES='^[^/]+/(\.git|\.agents|\.wordpress-org|\.distignore|\.distignore-wporg|\.wporg-links|\.gitattributes|\.gitignore|\.woodpecker\.yml|\.github|\.editorconfig|\.gitleaks\.toml|\.codacy\.yml|\.eslintrc\.json|phpmd\.xml(\.dist)?|sonar-project\.properties|\.aidevops\.json|\.task-counter|composer\.(json|lock)|phpcs\.xml(\.dist)?|phpstan(-baseline|-plugin)?\.neon(\.dist)?|vendor|AGENTS\.md|CLAUDE\.md|CODE_OF_CONDUCT\.md|CONTRIBUTING\.md|DEVELOPMENT\.md|LAUNCH\.md|SECURITY\.md|STANDARDS\.md|STYLING\.md|RELEASING\.md|ROADMAP\.md|STABILITY\.md|TESTING\.md|docs|scripts|dist|node_modules|reference-plugins|project-documents|packages|package(-lock)?\.json|pnpm-(lock|workspace)\.yaml|tsconfig(\.[A-Za-z0-9_-]+)?\.json|webpack\.config\.js|eslint\.config\.m?js|\.npmrc|\.nvmrc|\.browserslistrc)(/|$)|(^|/)(\.DS_Store|__MACOSX|Thumbs\.db)(/|$)|\.(bak|log|orig|swp)$'
readonly README_MAX_BYTES=10240
readonly SHORT_DESC_MAX=150
readonly MAX_TAGS=5
# AGENTS.md is read in every agent session; longer guidance goes in docs/.
readonly AGENTS_MD_MAX_LINES=150
# The guidance files AGENTS.md makes compulsory reading before any change.
readonly AGENTS_MD_READS="STANDARDS.md STYLING.md DEVELOPMENT.md RELEASING.md LAUNCH.md ATTRIBUTION.txt"
# The starter's Provenance ID (ATTRIBUTION.txt → Provenance); each plugin
# made from it has its own in its main file (scripts/provenance.sh).
readonly STARTER_PROVENANCE="wpas-e4502af0f07e8a92"
# The starter's repository, split so plugin_map leaves it unchanged, and the
# line only the starter's AGENTS.md has (scripts/rename-plugin.sh writes a
# plugin its own).
readonly STARTER_REPO="wpallstars/wp-plugin-""starter-template-for-ai-coding"
readonly STARTER_AGENTS_LINE="starter plugin: what every wpallstars plugin is made from"
# What a plugin made from the starter still has of the starter's own until
# it is replaced (check_starter_leftovers): banner words, the plug on the
# stack, the description, and the screenshots' Git blob ids. Split, so
# scripts/rename-plugin.sh leaves them unchanged.
readonly STARTER_HEADLINE=">Built with ""AI</text>"
readonly STARTER_TAGLINE="A clean start for ""WordPress plugins"
readonly STARTER_PLUG="The WordPress Plugins icon (Dashicons ""admin-plugins"
readonly STARTER_DESCRIPTION="A clean start for a ""WordPress plugin"
readonly STARTER_SCREENSHOTS="screenshot-1.png:f6c4b1fdc4b2440263193056ab03f78c5dd3a3b8 screenshot-2.png:94e0c48d55b5f126d02b2b81a4a00d6eac4b5718"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
# shellcheck source=scripts/lib/plugin.sh disable=SC1091 # followed only with -x
. "$SCRIPT_DIR/lib/plugin.sh"

# Set from the main file at the ref (plugin_identity).
SLUG=""
MAIN_FILE=""
VERSION_CONSTANT=""
# Paths only in the GitHub build (.distignore-wporg): the GitHub updater.
UPDATER_FILES=""
# The texts .wporg-links replaces in the WordPress.org build (affiliate links), one per line.
WPORG_LINK_TEXTS=""
# Referral parameters in addresses, which the WordPress.org build must not have.
readonly REFERRAL_QUERY='https?://[^]"'"'"' <>)]*([?&]|&amp;|&#038;)(ref|refcode|referralcode|referral_code|aff|affid|aff_id|affiliate|affiliate_id|irpid|irgwc|via|fpr|tap_a|r|bta|deal|start)=[^]"'"'"' <>)&]*'

ERRORS=0
WARNINGS=0
TMP_DIR=""
OFFLINE=0
USE_DOCKER=1
CHANGELOG_TXT=""
CORE_CHECK_ARGS=(--check)

die() {
	local message="$1"
	printf 'preflight: %s\n' "$message" >&2
	exit 2
}

usage() {
	sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'
	return 0
}

cleanup() {
	if [[ -n "$TMP_DIR" ]] && [[ -d "$TMP_DIR" ]]; then
		rm -rf "$TMP_DIR"
	fi
	return 0
}

ok() {
	local message="$1"
	printf '  ok     %s\n' "$message"
	return 0
}

err() {
	local message="$1"
	printf '  ERROR  %s\n' "$message"
	ERRORS=$((ERRORS + 1))
	return 0
}

warn() {
	local message="$1"
	printf '  warn   %s\n' "$message"
	WARNINGS=$((WARNINGS + 1))
	return 0
}

note() {
	local message="$1"
	printf '  note   %s\n' "$message"
	return 0
}

section() {
	local title="$1"
	printf '\n%s\n' "$title"
	return 0
}

# Indent standard input under a check's line (details of a warn or err).
indent() {
	sed 's/^/           /'
	return 0
}

# Value of "Key: value" in a header (plugin file comment or readme), case-insensitive.
field() {
	local text="$1"
	local key="$2"
	awk -v k="$key" '
		BEGIN { k = tolower(k) }
		{
			line = $0
			sub(/^[ \t*]*/, "", line)
			i = index(line, ":")
			if (i > 0 && tolower(substr(line, 1, i - 1)) == k) {
				v = substr(line, i + 1)
				gsub(/^[ \t]+|[ \t\r]+$/, "", v)
				print v
				exit
			}
		}' <<<"$text"
	return 0
}

# A licence name in one spelling, so "GPLv2 or later", "GPL-2.0-or-later"
# and "GPL-2.0+" compare equal, and so do "GPLv2" and "GPL-2.0-only".
license_key() {
	local key="$1"
	key="$(tr '[:upper:]' '[:lower:]' <<<"$key")"
	key="${key//+/orlater}"
	key="${key//[^a-z0-9]/}"
	key="${key/gplv/gpl}"
	key="${key/gpl20/gpl2}"
	key="${key/gpl30/gpl3}"
	key="${key%only}"
	printf '%s\n' "$key"
	return 0
}

# 1 if version a < b (numeric parts), else 0.
version_lt() {
	local a="$1"
	local b="$2"
	awk -v a="$a" -v b="$b" 'BEGIN {
		na = split(a, x, "."); nb = split(b, y, "."); n = (na > nb) ? na : nb
		for (i = 1; i <= n; i++) { if ((x[i] + 0) < (y[i] + 0)) { print 1; exit } if ((x[i] + 0) > (y[i] + 0)) { print 0; exit } }
		print 0 }'
	return 0
}

# HTTP status of a URL (000 when offline or unreachable).
http_status() {
	local url="$1"
	local code
	# curl prints 000 itself when it cannot connect, and exits non-zero.
	code="$(curl -sL -o /dev/null -m 20 -w '%{http_code}' "$url" || true)"
	printf '%s' "${code:-000}"
	return 0
}

# README.md's "Version: X.Y.Z" line under the intro, shown on GitHub and in
# the Read Me tab, must match the plugin's Version. A {PREFIX}_VERSION
# placeholder still works in the Read Me tab, but GitHub shows it as written.
check_readme_version() {
	local sha="$1"
	local version="$2"
	git cat-file -e "$sha:README.md" 2>/dev/null || return 0
	local line
	# Read to the end and keep the first match: sed quitting early would end
	# git show with SIGPIPE on a README over the pipe buffer (pipefail, set -e).
	line="$(git show "$sha:README.md" | sed -nE 's/^Version:[[:space:]]*//p')"
	line="${line%%$'\n'*}"
	if [[ -z "$line" ]]; then
		warn "README.md has no 'Version: $version' line under the intro (STANDARDS.md -> Structure)"
	elif [[ "$line" = "$version" ]]; then
		ok "README.md Version: matches"
	elif [[ "$line" = "{${VERSION_CONSTANT}}" ]]; then
		warn "README.md shows 'Version: $line' on GitHub; write the version ($version) instead"
	else
		err "README.md Version: is '$line', Version: is '$version'"
	fi
	return 0
}

check_versions() {
	local plugin_header="$1"
	local readme="$2"
	local main_php="$3"
	section "Versions and headers"

	local version constant stable
	version="$(field "$plugin_header" "Version")"
	# The define may be spread over lines (plugin_version_define).
	constant="$(plugin_version_define "$main_php" "$PLUGIN_CONST")"
	constant="${constant#*$'\t'}"
	stable="$(field "$readme" "Stable tag")"

	if grep -Eq '^[0-9]+\.[0-9]+(\.[0-9]+)?$' <<<"$version"; then
		ok "Version: $version (numbers only, so GitHub updates and WordPress.org treat it as stable)"
	else
		err "Version: '$version' is not X.Y.Z; pre-release versions on main are offered to sites still using Git Updater"
	fi
	if [[ "$constant" = "$version" ]]; then ok "version constant matches ($constant)"; else err "version constant is '$constant', Version: is '$version'"; fi
	if [[ "$stable" = "$version" ]]; then ok "readme.txt Stable tag matches"; else err "readme.txt Stable tag is '$stable', Version: is '$version'"; fi
	if [[ "$(printf '%s' "$stable" | tr '[:upper:]' '[:lower:]')" = "trunk" ]]; then err "Stable tag: trunk is not allowed for new plugins"; fi

	local key header_value readme_value
	for key in "Requires at least" "Requires PHP"; do
		header_value="$(field "$plugin_header" "$key")"
		readme_value="$(field "$readme" "$key")"
		if [[ -z "$header_value" ]]; then
			err "$MAIN_FILE has no '$key' header (WordPress reads it from the plugin file)"
		elif [[ -n "$readme_value" ]] && [[ "$header_value" != "$readme_value" ]]; then
			err "$key: $header_value in $MAIN_FILE, $readme_value in readme.txt"
		else
			ok "$key: $header_value"
		fi
	done

	if [[ "$PLUGIN_SELF_UPDATING" -eq 1 ]]; then
		ok "licensed add-on: its Update URI stays in Git (its shop owns the updates)"
	elif grep -Eiq '^[[:space:]*]*Update URI:' <<<"$main_php"; then
		err "Update URI header in $MAIN_FILE: scripts/build-release.sh adds it to the GitHub zip only (WordPress.org rejects it)"
	else
		ok "no Update URI header in Git (the GitHub zip gets one at build time)"
	fi

	local domain license plugin_uri author_uri
	domain="$(field "$plugin_header" "Text Domain")"
	if [[ "$domain" = "$SLUG" ]]; then ok "Text Domain: $domain"; else err "Text Domain is '$domain'; it must be the slug ($SLUG) for language packs"; fi
	license="$(field "$plugin_header" "License")"
	if grep -Eiq 'GPL' <<<"$license"; then ok "License: $license"; else err "License '$license' is not GPL-compatible as written"; fi
	if [[ "$(license_key "$license")" != "gpl3orlater" ]]; then
		warn "License '$license': the starter and plugins made from it are GPL-3.0-or-later with the terms in ATTRIBUTION.txt (STANDARDS.md → Structure)"
	fi
	plugin_uri="$(field "$plugin_header" "Plugin URI")"
	author_uri="$(field "$plugin_header" "Author URI")"
	if [[ -n "$plugin_uri" ]] && [[ "$plugin_uri" = "$author_uri" ]]; then
		warn "Plugin URI and Author URI are the same ($plugin_uri); WordPress.org asks for a Plugin URI unique to the plugin, or none"
	fi
	VERSION="$version"
	return 0
}

# Changelog text (a readme section or changelog.txt): an entry for the version,
# and no Unreleased section left. Text goes to grep -q as a here-string, never
# through a pipe: grep -q stops at the first match, and with pipefail the
# writer's SIGPIPE on text over 64 KB would fail a check that matched.
check_changelog() {
	local label="$1"
	local text="$2"
	local version="$3"
	if grep -Eq "^= *v?$version *=" <<<"$text"; then
		ok "$label changelog has $version"
	else
		warn "$label changelog has no '= $version =' entry"
	fi
	if grep -Eiq '^= *unreleased *=' <<<"$text"; then
		warn "$label changelog still has an Unreleased section; name it $version when releasing"
	fi
	return 0
}

check_readme() {
	local readme="$1"
	local plugin_header="$2"
	local version="$3"
	section "readme.txt"

	local bytes
	bytes="$(printf '%s' "$readme" | wc -c | tr -d ' ')"
	if [[ "$bytes" -le "$README_MAX_BYTES" ]]; then
		ok "size ${bytes} bytes ($((README_MAX_BYTES - bytes)) left)"
	else
		warn "size ${bytes} bytes; WordPress.org says over 10 KB may cause errors (keep the current changelog, move older entries to changelog.txt, trim the description)"
	fi

	local name readme_name
	name="$(field "$plugin_header" "Plugin Name")"
	readme_name="$(printf '%s\n' "$readme" | sed -n '1s/^===[[:space:]]*\(.*[^[:space:]]\)[[:space:]]*===.*/\1/p')"
	if [[ "$readme_name" = "$name" ]]; then ok "name matches the plugin header ($name)"; else warn "readme name '$readme_name' differs from Plugin Name '$name'"; fi

	local license readme_license
	license="$(field "$plugin_header" "License")"
	readme_license="$(field "$readme" "License")"
	if [[ -z "$readme_license" ]]; then
		err "no License: header"
	elif [[ "$(license_key "$readme_license")" = "$(license_key "$license")" ]]; then
		ok "License: $readme_license (the same as the plugin header)"
	else
		err "License '$readme_license' differs from the plugin header's '$license'"
	fi

	local short
	short="$(awk 'NR == 1 { next } !h && /^[ \t]*$/ { h = 1; next } h && /^==/ { exit } h && !/^[ \t]*$/ { print; exit }' <<<"$readme")"
	if [[ -z "$short" ]]; then
		err "no short description (the line after the header)"
	elif [[ "${#short}" -le "$SHORT_DESC_MAX" ]]; then
		ok "short description ${#short} characters"
	else
		warn "short description ${#short} characters; WordPress.org cuts it at $SHORT_DESC_MAX"
	fi

	local tags tag_count
	tags="$(field "$readme" "Tags")"
	tag_count="$(printf '%s\n' "$tags" | awk -F',' '{ print ($0 == "") ? 0 : NF }')"
	if [[ "$tag_count" -ge 1 ]] && [[ "$tag_count" -le "$MAX_TAGS" ]]; then ok "$tag_count tags"; else warn "$tag_count tags; WordPress.org shows at most $MAX_TAGS"; fi

	local tested
	tested="$(field "$readme" "Tested up to")"
	if grep -Eq '^[0-9]+\.[0-9]+$' <<<"$tested"; then
		ok "Tested up to: $tested"
	else
		err "Tested up to '$tested' should be a major version such as 6.8"
	fi
	if [[ "$OFFLINE" -eq 0 ]]; then
		local latest latest_major
		# The first offer is the latest release; later ones are older branches.
		latest="$(curl -s -m 20 'https://api.wordpress.org/core/version-check/1.7/' | grep -o '"current":"[0-9.]*"' | head -n 1 | cut -d'"' -f4 || true)"
		latest_major="$(printf '%s' "$latest" | cut -d. -f1-2)"
		if [[ -z "$latest_major" ]]; then
			note "could not read the latest WordPress version"
		elif [[ "$(version_lt "$tested" "$latest_major")" = "1" ]]; then
			warn "Tested up to $tested, latest WordPress is $latest; test and raise it"
		else
			ok "Tested up to is the latest WordPress ($latest)"
		fi
	fi

	check_changelog "readme.txt" "$(awk '/^== *[Cc]hangelog *==/ { c = 1; next } c && /^== / { exit } c' <<<"$readme")" "$version"
	if [[ -n "$CHANGELOG_TXT" ]]; then
		check_changelog "changelog.txt" "$CHANGELOG_TXT" "$version"
	fi
	if grep -Eiq '^== *upgrade notice *==' <<<"$readme"; then
		local notice
		notice="$(awk '/^== *[Uu]pgrade [Nn]otice *==/ { u = 1; next } u && /^== / { exit } u' <<<"$readme")"
		if grep -Eq "^= *v?$version *=" <<<"$notice"; then
			ok "upgrade notice has $version"
		else
			note "no upgrade notice for $version (optional)"
		fi
	fi
	return 0
}

check_wporg() {
	local readme="$1"
	local plugin_header="$2"
	section "WordPress.org listing"

	local name derived
	name="$(field "$plugin_header" "Plugin Name")"
	derived="$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+|-+$//g')"
	if [[ "$derived" = "$SLUG" ]]; then
		ok "the slug WordPress.org makes from '$name' is $SLUG"
	else
		warn "WordPress.org makes the slug from Plugin Name: '$name' becomes '$derived', not '$SLUG'. Ask for '$SLUG' in the submission notes (it can change only before approval), or the text domain will not match"
	fi
	if grep -Eiq '^(wordpress|wp|woocommerce|woo|gutenberg)([^a-z]|$)' <<<"$name"; then
		warn "Plugin Name starts with a trademark ('$name'); WordPress.org does not allow that"
	fi

	if [[ "$OFFLINE" -eq 1 ]]; then
		note "offline: slug and contributor profiles not checked"
		return 0
	fi
	local info
	info="$(curl -s -m 20 "https://api.wordpress.org/plugins/info/1.2/?action=plugin_information&request%5Bslug%5D=$SLUG&request%5Bfields%5D%5Bsections%5D=0" || true)"
	if grep -q '"error"' <<<"$info"; then
		note "slug $SLUG is not listed on WordPress.org yet"
	elif [[ -n "$info" ]]; then
		note "slug $SLUG is already listed on WordPress.org; check it is this plugin"
	fi

	local contributors user status
	local -a users=()
	contributors="$(field "$readme" "Contributors")"
	if [[ -z "$contributors" ]]; then
		err "readme.txt has no Contributors"
	fi
	# read -a splits without globbing (a name such as * stays as written).
	read -r -a users <<<"${contributors//,/ }"
	for user in ${users[@]+"${users[@]}"}; do
		status="$(http_status "https://profiles.wordpress.org/$user/")"
		case "$status" in
		200) ok "contributor $user has a WordPress.org profile" ;;
		000) note "could not check contributor $user" ;;
		*) warn "contributor '$user' has no WordPress.org profile (HTTP $status); Contributors must be WordPress.org usernames, case-sensitive" ;;
		esac
	done
	return 0
}

# WIDTHxHEIGHT of a PNG at the ref, from its header (empty if not a PNG).
png_size() {
	local sha="$1"
	local path="$2"
	local bytes
	# od stops reading after the header, so git may get SIGPIPE: ignore that.
	bytes="$(git cat-file blob "$sha:$path" 2>/dev/null | od -An -tu1 -N24 || true)"
	awk '{ for (i = 1; i <= NF; i++) b[++n] = $i }
		END {
			if (n < 24 || b[2] != 80 || b[3] != 78 || b[4] != 71) exit
			printf "%dx%d", ((b[17] * 256 + b[18]) * 256 + b[19]) * 256 + b[20], ((b[21] * 256 + b[22]) * 256 + b[23]) * 256 + b[24]
		}' <<<"$bytes"
	return 0
}

# The listing images in .wordpress-org/ (copied to WordPress.org's SVN
# assets/ folder): banners and icons at their sizes, and screenshot-N files
# numbered from 1 with one readme.txt caption each.
check_wporg_assets() {
	local sha="$1"
	local readme="$2"
	section "WordPress.org assets (.wordpress-org/)"

	local files
	files="$(git ls-tree --name-only "$sha" .wordpress-org/ | sed 's|^\.wordpress-org/||')"

	local spec name size found file
	for spec in banner:772x250 banner:1544x500 icon:128x128 icon:256x256; do
		name="${spec%%:*}-${spec#*:}"
		found=""
		for file in "$name.png" "$name.jpg"; do
			grep -qxF "$file" <<<"$files" && found="$file" && break
		done
		if [[ -z "$found" ]]; then
			if [[ "${spec%%:*}" = icon ]]; then
				warn "no $name.png; WordPress.org shows a generated pattern instead (scripts/build-banner.sh builds it from icon.svg)"
			else
				warn "no $name.png; the WordPress.org page has no banner (scripts/build-banner.sh builds it from banner.svg)"
			fi
			continue
		fi
		size="$(png_size "$sha" ".wordpress-org/$found")"
		if [[ -z "$size" ]]; then
			note "$found: size not checked (not a PNG)"
		elif [[ "$size" = "${spec#*:}" ]]; then
			ok "$found ($size)"
		else
			warn "$found is $size, not ${spec#*:}"
		fi
	done
	if grep -qxF "icon.svg" <<<"$files"; then
		ok "icon.svg"
	else
		warn "no icon.svg; every plugin has an icon, which scripts/build-banner.sh turns into the listing PNGs and admin/images/icon.svg (STANDARDS.md → Structure)"
	fi
	# The shipped copy every updater (the GitHub updater, or a plugin's own)
	# shows on the Updates screen, whatever the update channel.
	if git cat-file -e "$sha:admin/images/icon.svg" 2>/dev/null; then
		ok "admin/images/icon.svg (Updates screen icon)"
	else
		warn "no admin/images/icon.svg; the Updates screen shows WordPress's plug for this plugin's updates (scripts/build-banner.sh builds it from .wordpress-org/icon.svg)"
	fi
	# The View details banner (words clear of WordPress's name box), when
	# banner.svg has that layout.
	if grep -q '<g id="words-details"' < <(git show "$sha:.wordpress-org/banner.svg" 2>/dev/null); then
		if git cat-file -e "$sha:admin/images/banner-details.svg" 2>/dev/null; then
			ok "admin/images/banner-details.svg (View details banner)"
		else
			warn "no admin/images/banner-details.svg; View details for GitHub updates shows the Read Me banner, under WordPress's name box (scripts/build-banner.sh builds it)"
		fi
	fi

	local shots captions
	shots="$(grep -E '^screenshot-[0-9]+\.(png|jpe?g|gif)$' <<<"$files" | sed -E 's/^screenshot-([0-9]+)\..*/\1/' | sort -n || true)"
	captions="$(awk '/^== *[Ss]creenshots *==/ { s = 1; next } s && /^== / { exit } s && /^[0-9]+\. / { sub(/\..*/, ""); print }' <<<"$readme" | sort -n)"
	if [[ -z "$shots" ]] && [[ -z "$captions" ]]; then
		note "no screenshots"
		return 0
	fi
	local numbers dupes count
	numbers="$(sort -un <<<"$shots")"
	dupes="$(uniq -d <<<"$shots")"
	[[ -z "$dupes" ]] || err "more than one screenshot file for number $(number_list "$dupes") (keep one of .png, .jpg, .gif)"
	count="$(grep -c . <<<"$numbers" || true)"
	if [[ "$count" -gt 0 ]] && [[ "$numbers" != "$(seq 1 "$count")" ]]; then
		err "screenshot files are numbered $(number_list "$numbers"); WordPress.org needs 1, 2, 3 and so on with no gaps"
	fi
	if [[ "$numbers" = "$(sort -un <<<"$captions")" ]]; then
		ok "$count screenshots, each with a readme.txt caption"
	else
		err "screenshot files ($(number_list "$numbers")) and readme.txt Screenshots captions ($(number_list "$captions")) do not match: one caption per .wordpress-org/screenshot-N file; GitHub-only pictures go in docs/images/"
	fi

	# The shipped copies the GitHub updater shows in View details.
	local shipped missing number
	shipped="$(git ls-tree --name-only "$sha" admin/images/ | sed -nE 's|^admin/images/screenshot-([0-9]+)\.webp$|\1|p' | sort -n)"
	missing=""
	while IFS= read -r number; do
		[[ -n "$number" ]] || continue
		grep -qxF "$number" <<<"$shipped" || missing="$missing$number"$'\n'
	done <<<"$numbers"
	if [[ -n "$missing" ]]; then
		warn "no admin/images/screenshot-N.webp for $(number_list "$missing"); View details for GitHub updates has no Screenshots tab (scripts/build-banner.sh builds them)"
	elif [[ "$count" -gt 0 ]]; then
		ok "admin/images/screenshot-N.webp (View details screenshots)"
	fi
	return 0
}

# Numbers, one per line, as "1, 2, 3" ("none" when there are none).
number_list() {
	local numbers="$1"
	local list
	list="$(grep . <<<"$numbers" | paste -sd ',' - | sed 's/,/, /g' || true)"
	printf '%s' "${list:-none}"
	return 0
}

# Lint PHP (PHP 7.4 in Docker when possible) and JS in an unpacked build.
check_syntax() {
	local dir="$1"
	local label="$2"
	local out php_label
	local expected
	expected="$(find "$dir" -name '*.php' | wc -l | tr -d ' ')"
	if [[ "$USE_DOCKER" -eq 1 ]] && command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
		local image="php:7.4-cli"
		if docker image inspect wordpress:php7.4-apache >/dev/null 2>&1; then image="wordpress:php7.4-apache"; fi
		out="$(docker run --rm -v "$dir:/src:ro" "$image" sh -c 'find /src -name "*.php" -exec php -l {} \;' 2>&1 || true)"
		php_label="PHP 7.4 syntax ($image)"
	elif command -v php >/dev/null 2>&1; then
		out="$(find "$dir" -name '*.php' -exec php -l {} \; 2>&1 || true)"
		php_label="PHP syntax ($(php -r 'echo PHP_VERSION;'); not 7.4)"
	else
		out=""
		php_label=""
		warn "$label: no PHP to lint with"
	fi
	if [[ -n "$php_label" ]]; then
		# Count the files php -l passed, so a lint that never ran cannot pass.
		local passed problems
		passed="$(printf '%s\n' "$out" | grep -c '^No syntax errors' || true)"
		problems="$(printf '%s\n' "$out" | grep -v '^No syntax errors' | grep -v '^[[:space:]]*$' || true)"
		if [[ -z "$problems" ]] && [[ "$passed" -eq "$expected" ]] && [[ "$expected" -gt 0 ]]; then
			ok "$label: $php_label, $passed files"
		elif [[ -z "$problems" ]]; then
			err "$label: PHP lint checked $passed of $expected files"
		else
			err "$label: $php_label errors:"
			printf '%s\n' "$problems" | indent
		fi
	fi
	if command -v node >/dev/null 2>&1; then
		out="$(find "$dir" -name '*.js' -exec node --check {} \; 2>&1 || true)"
		if [[ -z "$out" ]]; then ok "$label: JS syntax"; else err "$label: JS syntax errors:"; printf '%s\n' "$out" | indent; fi
	else
		warn "$label: node not found, JS not checked"
	fi
	return 0
}

# Every assets/**/*.js|css of a build has its .min sibling, which keeps the
# file's Provenance line (ATTRIBUTION.txt), and the minified JavaScript parses.
check_min_assets() {
	local dir="$1"
	local label="$2"
	[[ -d "$dir/assets" ]] || return 0
	local file ext min bad=0 count=0
	while IFS= read -r -d '' file; do
		ext="${file##*.}"
		min="${file%.*}.min.$ext"
		count=$((count + 1))
		if [[ ! -s "$min" ]]; then
			err "$label: ${file#"$dir"/} has no minified copy"
			bad=1
		elif grep -q 'Provenance:' "$file" && ! grep -q 'Provenance:' "$min"; then
			err "$label: ${min#"$dir"/} lost the file's licence and Provenance lines (ATTRIBUTION.txt)"
			bad=1
		elif [[ "$ext" = "js" ]] && command -v node >/dev/null 2>&1 && ! node --check "$min" >/dev/null 2>&1; then
			err "$label: ${min#"$dir"/} does not parse"
			bad=1
		fi
	done < <(find "$dir/assets" -type f \( -name '*.js' -o -name '*.css' \) ! -name '*.min.js' ! -name '*.min.css' -print0)
	if [[ "$count" -gt 0 ]] && [[ "$bad" -eq 0 ]]; then ok "$label: $count front-end file(s) have minified copies"; fi
	return 0
}

# Shared checks for a release zip; prints its unpacked folder in UNPACKED.
check_zip() {
	local zip_path="$1"
	local label="$2"
	local dir="$TMP_DIR/unpacked-$label"
	local list tops dev size
	list="$(unzip -Z1 "$zip_path")"
	tops="$(printf '%s\n' "$list" | cut -d/ -f1 | sort -u | tr '\n' ' ')"
	if [[ "$tops" = "$SLUG " ]]; then ok "$label: one $SLUG/ folder"; else err "$label: top level is '$tops', must be only $SLUG/"; fi
	if grep -qx "$SLUG/$MAIN_FILE" <<<"$list"; then ok "$label: $SLUG/$MAIN_FILE present"; else err "$label: $SLUG/$MAIN_FILE missing"; fi
	if grep -qx "$SLUG/LICENSE" <<<"$list"; then ok "$label: LICENSE present"; else err "$label: LICENSE missing (the GPL needs its text shipped with the code)"; fi
	if grep -qx "$SLUG/ATTRIBUTION.txt" <<<"$list"; then ok "$label: ATTRIBUTION.txt present"; else err "$label: ATTRIBUTION.txt missing (the licence's additional terms go with the code)"; fi
	dev="$(printf '%s\n' "$list" | grep -E "$DEV_FILES" || true)"
	if [[ -z "$dev" ]]; then ok "$label: no development files"; else err "$label: development files: $(printf '%s' "$dev" | tr '\n' ' ')"; fi
	size="$(wc -c <"$zip_path" | tr -d ' ')"
	note "$label: $(basename "$zip_path"), $((size / 1024)) KB, $(printf '%s\n' "$list" | grep -cv '/$') files"
	mkdir -p "$dir"
	unzip -q "$zip_path" -d "$dir"
	check_syntax "$dir" "$label"
	check_min_assets "$dir/$SLUG" "$label"
	UNPACKED="$dir/$SLUG"
	return 0
}

# Each path in .distignore-wporg: in the GitHub build (present), not in the
# WordPress.org build (absent). Read line by line, so no path is globbed
# against the current folder; rsync patterns with wildcards are not checked.
check_updater_files() {
	local dir="$1"
	local label="$2"
	local want="$3"
	local path
	while IFS= read -r path; do
		[[ -n "$path" ]] || continue
		case "$path" in
		*[\*\?\[]*)
			note "$label: $path is a pattern, not checked"
			continue
			;;
		*) ;;
		esac
		if [[ "$want" = "present" ]]; then
			if [[ -e "$dir/$path" ]]; then ok "$label: has $path"; else err "$label: $path missing (listed in .distignore-wporg)"; fi
		elif [[ -e "$dir/$path" ]]; then
			err "$label: $path must not be in the WordPress.org build"
		else
			ok "$label: no $path"
		fi
	done <<<"$UPDATER_FILES"
	return 0
}

# Whether a text from .wporg-links is still in a folder, matched as
# build-release.sh (replace_wporg_links) replaces it: in its three & forms,
# and, when it ends in a letter, digit or one of _ % / + ~ . -, not where
# the link goes on. Returns 0 when it is found.
wporg_text_left() {
	local text="$1"
	local dir="$2"
	WPORG_TEXT="$text" perl -MFile::Find -e '
		my $from = $ENV{WPORG_TEXT};
		my $end  = $from =~ m{[A-Za-z0-9_%/+~.-]\z} ? q{(?![A-Za-z0-9_%/+~-]|\.[A-Za-z0-9_%/+~-])} : q{};
		my @res  = map { (my $f = $from) =~ s/&/$_/g; qr/\Q$f\E$end/ } ("&", "&amp;", "&#038;");
		my $found = 0;
		find({ no_chdir => 1, wanted => sub {
			return if $found || !-f $_;
			open(my $fh, "<", $_) or return;
			local $/;
			my $content = <$fh>;
			for my $re (@res) { if ($content =~ $re) { $found = 1; last } }
		} }, $ARGV[0]);
		exit($found ? 0 : 1);
	' "$dir" || return 1
	return 0
}

# A licensed add-on's one zip: no GitHub updater, no WordPress.org build.
check_addon_build() {
	local zip="$1"
	UNPACKED=""
	check_zip "$zip" "addon"
	if grep -Eq "^[[:space:]*]*Update URI:" "$UNPACKED/$MAIN_FILE"; then ok "addon: has its Update URI header"; else err "addon: no Update URI header in $MAIN_FILE"; fi
	# Sold through the wpallstars.com shop: the shared licence library must
	# ship, and the main file must name the shop's product.
	if grep -Eiq "^[[:space:]*]*Update URI:[[:space:]]*https://www\.wpallstars\.com/?[[:space:]]*$" "$UNPACKED/$MAIN_FILE"; then
		if grep -Eq "^[[:space:]*]*Licence Item:[[:space:]]*[0-9]+[[:space:]]*$" "$UNPACKED/$MAIN_FILE"; then ok "addon: has its Licence Item header"; else err "addon: Update URI on wpallstars.com but no Licence Item: <product ID> header in $MAIN_FILE"; fi
		if [[ -f "$UNPACKED/includes/wpallstars-licence/load.php" && -f "$UNPACKED/includes/wpallstars-licence/class-wpallstars-licence.php" ]]; then ok "addon: ships includes/wpallstars-licence/"; else err "addon: Update URI on wpallstars.com but includes/wpallstars-licence/ is not in the zip, so it can never update"; fi
	fi
	return 0
}

check_builds() {
	local github_zip="$1"
	local wporg_zip="$2"
	local version="$3"
	section "Release zips"

	if [[ "$(basename "$github_zip")" = "$SLUG-$version.zip" ]]; then
		ok "GitHub asset name $SLUG-$version.zip (sites install only that name)"
	else
		err "GitHub asset is $(basename "$github_zip"), expected $SLUG-$version.zip"
	fi
	if [[ "$PLUGIN_SELF_UPDATING" -eq 1 ]]; then
		check_addon_build "$github_zip"
		return 0
	fi
	case "$(basename "$wporg_zip")" in
	"$SLUG"*) err "WordPress.org zip name starts with $SLUG; sites could install it from GitHub" ;;
	*) ok "WordPress.org zip name does not start with $SLUG" ;;
	esac

	UNPACKED=""
	check_zip "$github_zip" "github"
	local github_dir="$UNPACKED"
	if [[ -z "$UPDATER_FILES" ]]; then
		note "no .distignore-wporg: both builds hold the same files"
	fi
	check_updater_files "$github_dir" "github" "present"
	if grep -Eq "^[[:space:]*]*GitHub Plugin URI:" "$github_dir/$MAIN_FILE"; then ok "github: has the GitHub Plugin URI header"; else err "github: no GitHub Plugin URI header, sites cannot update it from GitHub"; fi
	if grep -Eq "^[[:space:]*]*Update URI:[[:space:]]*https://github\.com/" "$github_dir/$MAIN_FILE"; then
		ok "github: has an Update URI on github.com (WordPress.org never offers a same-slug plugin for it)"
	else
		err "github: no Update URI on github.com; WordPress.org could offer another plugin with the same slug"
	fi

	check_zip "$wporg_zip" "wporg"
	local wporg_dir="$UNPACKED"
	check_updater_files "$wporg_dir" "wporg" "absent"
	if grep -Eq "^[[:space:]*]*($UPDATER_HEADERS):" "$wporg_dir/$MAIN_FILE"; then err "wporg: GitHub updater header lines still in $MAIN_FILE"; else ok "wporg: no GitHub updater header lines"; fi
	if compgen -G "$wporg_dir/admin/images/screenshot-*" >/dev/null; then
		err "wporg: admin/images/screenshot-* in the WordPress.org build (only the GitHub updater shows them)"
	elif compgen -G "$github_dir/admin/images/screenshot-*" >/dev/null; then
		ok "wporg: no admin/images/screenshot-* (GitHub build only)"
	fi
	if [[ -e "$wporg_dir/admin/images/banner-details.svg" ]]; then
		err "wporg: admin/images/banner-details.svg in the WordPress.org build (only the GitHub updater shows it)"
	elif [[ -e "$github_dir/admin/images/banner-details.svg" ]]; then
		ok "wporg: no admin/images/banner-details.svg (GitHub build only)"
	fi
	local text escaped left=""
	if [[ -n "$WPORG_LINK_TEXTS" ]]; then
		while IFS= read -r text; do
			[[ -n "$text" ]] || continue
			escaped="${text//&/&amp;}"
			# A quick fixed-string search first; then the whole-link match
			# build-release.sh replaces with (?ref=alice2 is not ?ref=alice).
			if grep -rFqs -e "$text" -e "$escaped" -e "${text//&/&#038;}" "$wporg_dir" && wporg_text_left "$text" "$wporg_dir"; then
				left="$left $text"
			fi
		done <<<"$WPORG_LINK_TEXTS"
		if [[ -z "$left" ]]; then
			ok "wporg: every text in .wporg-links replaced ($(grep -c . <<<"$WPORG_LINK_TEXTS"))"
		else
			err "wporg: still has texts .wporg-links replaces:$left"
		fi
	fi
	local hits
	hits="$(grep -rEohi --include='*.php' --include='*.js' --include='*.txt' --include='*.json' --include='*.html' --include='*.md' --include='*.css' --include='*.svg' --include='*.xml' --include='*.pot' --include='*.po' "$REFERRAL_QUERY" "$wporg_dir" 2>/dev/null | sort -u || true)"
	if [[ -z "$hits" ]]; then
		ok "wporg: no addresses with referral parameters"
	else
		warn "wporg: addresses with referral parameters (WordPress.org builds carry no affiliate links: list them in .wporg-links):"
		printf '%s\n' "$hits" | cut -c1-160 | indent
	fi
	hits="$(grep -rEl --include='*.php' --include='*.js' 'gu_override_dot_org|api\.github\.com/repos|Plugin_Upgrader|Theme_Upgrader|site_transient_update_plugins|auto_update_(plugin|theme)' "$wporg_dir" 2>/dev/null | sed "s|^$wporg_dir/||" || true)"
	if [[ -z "$hits" ]]; then
		ok "wporg: no code that installs or updates plugins from elsewhere"
	else
		warn "wporg: check these install or update code (guideline 8 allows only WordPress.org sources): $(printf '%s' "$hits" | tr '\n' ' ')"
	fi

	check_remote_assets "$wporg_dir"

	# Checks for parts only some plugins have; each runs when its files exist.
	# A plugin's own checks: scripts/preflight-plugin.sh defines plugin_preflight,
	# which gets the unpacked GitHub build and can use section, ok, warn and err.
	if [[ -f "$SCRIPT_DIR/preflight-plugin.sh" ]]; then
		# shellcheck source=/dev/null
		. "$SCRIPT_DIR/preflight-plugin.sh"
		plugin_preflight "$github_dir"
	fi
	if [[ -f "$SCRIPT_DIR/replaced-plugins.php" ]]; then
		check_replaced_count "$github_dir"
	fi
	return 0
}

# Scripts and styles from other sites, and hosts in code that readme.txt
# does not name (guideline 8), in the unpacked WordPress.org build.
check_remote_assets() {
	local wporg_dir="$1"
	local hits
	section "Remote assets and services (WordPress.org build)"
	hits="$(grep -rEn "(wp_(enqueue|register)_(script|style)|<script|<link)[^;]*['\"](https?:)?//" "$wporg_dir" --include='*.php' 2>/dev/null | sed "s|^$wporg_dir/||" | cut -c1-160 || true)"
	if [[ -z "$hits" ]]; then ok "no scripts or styles loaded from other sites"; else warn "scripts or styles from other sites (guideline 8: ship them in the plugin unless they are part of a service):"; printf '%s\n' "$hits" | indent; fi
	local readme_text hosts host missing=""
	readme_text="$(cat "$wporg_dir/readme.txt")"
	hosts="$(grep -rEoh 'https?://[A-Za-z0-9.-]+\.[a-z]{2,}' "$wporg_dir/includes" "$wporg_dir/blocks" 2>/dev/null | sed -E 's|https?://||; s|^www\.||' | sort -u || true)"
	for host in $hosts; do
		case "$host" in
		w3.org | gnu.org | wordpress.org | *.wordpress.org | w.org | *.w.org | wp.org | *.wp.org | example.com | *.example.com) continue ;;
		*) ;;
		esac
		if ! grep -Fqi "$host" <<<"$readme_text"; then missing="$missing $host"; fi
	done
	if [[ -z "$missing" ]]; then
		ok "every host in includes/ and blocks/ is named in readme.txt"
	else
		note "hosts in code not named in readme.txt (fine if they are only links; services the plugin contacts need an External services entry):$missing"
	fi
	return 0
}

# README.md's "<Plugin Name> replaces **N plugins**" line matches the
# 'replaces' entries in the code (scripts/replaced-plugins.php).
check_replaced_count() {
	local dir="$1"
	section "Replaced plugins"
	if ! command -v php >/dev/null 2>&1; then
		warn "php not found, the replaced plugins count in README.md was not checked"
		return 0
	fi
	local out
	if out="$(php "$SCRIPT_DIR/replaced-plugins.php" --check "$dir" 2>&1)"; then
		ok "$out"
	else
		err "$out"
	fi
	return 0
}

# Core files match the starter's (scripts/sync-core.sh --check), when a
# checkout of the starter is at hand. A warning, not an error: the starter's
# checkout may be behind, and only a person can tell which side is right.
check_core_files() {
	section "Core files"
	local out status=0
	out="$(bash "$SCRIPT_DIR/sync-core.sh" "${CORE_CHECK_ARGS[@]}" 2>&1)" || status=$?
	case "$status" in
	0) ok "$(printf '%s\n' "$out" | tail -n 1)" ;;
	1) warn "$(printf '%s\n' "$out" | sed -n '2,$p' | tr '\n' ' ')" ;;
	*)
		if [[ ${#CORE_CHECK_ARGS[@]} -gt 1 ]]; then
			err "not compared: ${out#sync-core: }"
		else
			note "not compared: ${out#sync-core: }"
		fi
		;;
	esac
	return 0
}

# The public core classes (scripts/core-public-classes.txt at the release
# ref), one per line. Without the file (a plugin synced before it), the two
# panel-note classes, the feature API before it, are public.
core_public_classes() {
	local sha="$1"
	local file="$sha:scripts/core-public-classes.txt"
	local list line
	if ! list="$(git show "$file" 2>/dev/null)"; then
		printf '%s\n' "${PLUGIN_CSS}-panel-note" "${PLUGIN_CSS}-panel-note--warning"
		return 0
	fi
	while IFS= read -r line; do
		line="${line%%#*}"
		line="${line//[[:space:]]/}"
		[[ -n "$line" ]] || continue
		# A copy not renamed yet keeps the starter's prefix.
		[[ "$line" != "w""ps-"* ]] || line="$PLUGIN_CSS-${line#w""ps-}"
		printf '%s\n' "$line"
	done <<<"$list"
	return 0
}

# Core stylesheets are a library: plugin-own code may use their public
# classes (core_public_classes()) in markup, never restyle any core class,
# and leaves internal ones alone, which a starter sync can change. Read the
# manifest, the list and sources at the release ref, not from the checkout
# running this check.
check_core_class_names() {
	local sha="$1"
	section "Core class names"
	local manifest path stylesheet classes="" public matches location class kind name problems=0
	local exclusions=(':(exclude,glob)assets/build/**' ':(exclude,glob)**/vendor/**' ':(exclude,glob)**/node_modules/**')
	if ! manifest="$(git show 2>/dev/null "$sha:scripts/core-files.txt")"; then
		warn "scripts/core-files.txt missing: core class names were not checked"
		return 0
	fi
	while IFS= read -r path; do
		path="${path%"${path##*[![:space:]]}"}"
		# Older manifests retain the starter's prefix; newer syncs rename it.
		path="${path//wpstart""er/$PLUGIN_PREFIX}"
		case "$path" in
		"" | \#*) continue ;;
		*/) exclusions+=(":(exclude)$path**") ;;
		*) exclusions+=(":(exclude,literal)$path") ;;
		esac
		case "$path" in
		*.css | */)
			while IFS= read -r stylesheet; do
				stylesheet=":(literal)$stylesheet"
				classes+="$(git grep -h -o -E "\\.${PLUGIN_CSS}-[a-z0-9_-]+" "$sha" -- "$stylesheet" || true)"$'\n'
			done < <(git ls-tree -r --name-only "$sha" -- "$path" | grep '\.css$' || true)
			;;
		*) : ;; # Other core files have no stylesheet classes to collect.
		esac
	done <<<"$manifest"
	classes="$(printf '%s\n' "$classes" | sed -e '/^$/d' -e 's/^\.//' | sort -u)"
	public="$(core_public_classes "$sha")"
	if [[ -z "$classes" ]]; then
		warn "no core block classes found: core class names were not checked"
		return 0
	fi
	matches="$(core_class_matches "$sha" "$classes" "$public" "${exclusions[@]}")"
	while read -r location class kind; do
		[[ -n "$location" ]] || continue
		name="${class#"$PLUGIN_CSS"-}"
		if [[ "$kind" == "restyles" ]]; then
			warn "$location restyles core class .$class: give the plugin's own component a plugin-own name such as .${PLUGIN_CSS}-<screen>-$name, and leave .$class as core styles it"
		else
			warn "$location reuses internal core class .$class (not in scripts/core-public-classes.txt): use a plugin-own name such as .${PLUGIN_CSS}-<screen>-$name"
		fi
		problems=1
	done <<<"$matches"
	[[ "$problems" -eq 1 ]] || ok "plugin-own source uses only public core classes and restyles none"
	return 0
}

# Lines of plugin-own source at the release ref that use core classes, for
# check_core_class_names(): "file:line class restyles|reuses" each. Takes
# the ref, the core classes, the public ones (one per line) and the
# git pathspecs that leave out core files and build output.
core_class_matches() {
	local sha="$1"
	local classes="$2"
	local public="$3"
	shift 3
	# Git finds candidate lines; Perl checks whole class tokens. In CSS, a
	# selector restyles a core class (public or not, elements included)
	# when its last compound selector has it, and reuses an internal block
	# when any part has it: .{css}-dark .{css}-app-card is fine. So is a
	# dark palette on html.{css}-dark alone: a rule that sets only custom
	# properties, color-scheme and the background. Comments, also over
	# several lines, are left out. Elsewhere, literal class/className
	# attributes, className expressions, classList.add calls and selector
	# strings reuse an internal block. This is advisory, not a parser for
	# dynamically assembled class names.
	git grep -n -I -F -f <(printf '%s\n' "$classes") "$sha" -- '*.php' '*.js' '*.jsx' '*.ts' '*.tsx' '*.css' "$@" | CORE_CLASSES="$classes" PUBLIC_CLASSES="$public" CORE_REF="$sha" DARK_CLASS="${PLUGIN_CSS}-dark" perl -ne '
		BEGIN {
			@classes = split /\n/, $ENV{CORE_CLASSES};
			%public = map { $_ => 1 } split /\n/, $ENV{PUBLIC_CLASSES};
			($ref, $dark) = ($ENV{CORE_REF}, $ENV{DARK_CLASS});
		}
		# A stylesheet at the release ref, its comments blanked and its
		# line breaks kept, so a line number still finds its line.
		sub uncommented {
			my ($path) = @_;
			my $source = q{};
			if (open my $fh, q{-|}, q{git}, q{show}, qq{$ref:$path}) {
				local $/;
				$source = <$fh> // q{};
				close $fh;
			}
			$source =~ s{(?<comment>/\*.*?\*/)}{ (my $c = $+{comment}) =~ s/[^\n]/ /g; $c }gse;
			return [split /\n/, $source, -1];
		}
		# Whether the rule starting on this line sets only a dark palette.
		sub palette {
			my ($lines, $index) = @_;
			my $last = $index + 200 < $#$lines ? $index + 200 : $#$lines;
			my $rest = join qq{\n}, @$lines[$index .. $last];
			return 0 unless $rest =~ /\{(?<body>[^{}]*)\}/;
			my @declarations = grep { /\S/ } split /;/, $+{body};
			return @declarations && !grep { !/\A\s*(?:--[\w-]+|color-scheme|background(?:-color)?)\s*:/i } @declarations;
		}
		next unless s/^[^:]+:(?<file>.*?):(?<number>[0-9]+)://;
		my ($file, $number, $line, %seen) = ($+{file}, $+{number}, $_);
		my $location = qq{$file:$number};
		my $report = sub { print qq{$location $_[0] $_[1]\n} unless $seen{$_[0]}++; };
		my $internal = sub { !$public{$_[0]} && $_[0] !~ /__/ };
		if ($file =~ /\.css\z/) {
			my $lines = $css{$file} //= uncommented($file);
			# Only selectors: the part before {, or a line of a selector list.
			my $text = $lines->[$number - 1] // q{};
			next unless $text =~ /\S/;
			if ($text !~ s/\{.*//s) {
				next if $text =~ /[;}]\s*\z/;
			}
			# Drop :is(), :not() and other arguments first, so their commas
			# do not split the list and their classes are not the subject.
			(my $flat = $text) =~ s/\s+\z//;
			1 while $flat =~ s/\([^()]*\)//g;
			my @subjects = map { (my $s = $_) =~ s/\s+\z//; $s =~ s/^.*[\s>+~]//s; $s } split /,/, $flat;
			for my $class (@classes) {
				my $match = qr/\.\Q$class\E(?![a-zA-Z0-9_-])/;
				my @hits = grep { $_ =~ $match } @subjects;
				if ($class eq $dark && @hits && !grep { !/\A(?:html|:root)?\.\Q$dark\E\z/ } @hits) {
					@hits = () if palette($lines, $number - 1);
				}
				if (@hits) {
					$report->($class, q{restyles});
				} elsif ($internal->($class) && $text =~ $match) {
					$report->($class, q{reuses});
				}
			}
			next;
		}
		my @attributes = $line =~ /\bclass(?:Name)?\s*=\s*\{?\s*[\x22\x27`]([^\x22\x27`]*?)[\x22\x27`]/g;
		my @contexts = $line =~ /\bclassName\s*=\s*\{([^}]*)\}/g;
		push @contexts, $line =~ /\bclassList\s*\.\s*add\s*\(([^)]*)\)/g;
		for my $context (@contexts) {
			while ($context =~ /([\x22\x27`])(?<literal>(?:\\.|(?!\1)[^\\])*)\1/g) {
				push @attributes, $+{literal};
			}
		}
		for my $class (grep { $internal->($_) } @classes) {
			my $selector = $line =~ /\.\Q$class\E(?![a-zA-Z0-9_-])/;
			my $attribute = grep { /(?<!\S)\Q$class\E(?!\S)/ } @attributes;
			$report->($class, q{reuses}) if $selector || $attribute;
		}
	' || true
	return 0
}

# AGENTS.md stays a short map (STANDARDS.md → Agent docs): under
# AGENTS_MD_MAX_LINES lines, it names each shared guidance file agents must
# read (AGENTS_MD_READS), CLAUDE.md points to it, a plugin's is its own (not
# the starter's), and it names every docs/*.md (top level) and only ones
# that exist, so agents find each task doc. Warnings: only a person can
# judge what moves.
check_agent_docs() {
	local sha="$1"
	section "Agent docs"
	local agents
	if ! agents="$(git show "$sha:AGENTS.md" 2>/dev/null)"; then
		warn "AGENTS.md missing: agents need the plugin's names and its own rules"
		return 0
	fi
	local lines problems=0
	lines="$(printf '%s\n' "$agents" | wc -l | tr -d ' ')"
	if [[ "$lines" -gt "$AGENTS_MD_MAX_LINES" ]]; then
		warn "AGENTS.md is $lines lines (most $AGENTS_MD_MAX_LINES): move sections only one kind of task needs to docs/, with one line saying when to read each"
		problems=1
	fi
	# The files AGENTS.md makes compulsory reading (STANDARDS.md → Agent
	# docs), each one the plugin has.
	local doc claude missing=()
	for doc in $AGENTS_MD_READS; do
		git cat-file -e "$sha:$doc" 2>/dev/null || continue
		grep -qF "$doc" <<<"$agents" || missing+=("$doc")
	done
	if [[ "${#missing[@]}" -gt 0 ]]; then
		warn "AGENTS.md does not tell agents to read ${missing[*]} before any change (STANDARDS.md → Agent docs)"
		problems=1
	fi
	claude=""
	if git cat-file -e "$sha:CLAUDE.md" 2>/dev/null; then
		claude="$(git show "$sha:CLAUDE.md")"
	fi
	if ! grep -qF 'AGENTS.md' <<<"$claude"; then
		warn "no CLAUDE.md pointing to AGENTS.md: Claude Code reads CLAUDE.md, not AGENTS.md (scripts/sync-core.sh copies the starter's)"
		problems=1
	fi
	if [[ "$PLUGIN_REPO" != "$STARTER_REPO" ]] && grep -qF "$STARTER_AGENTS_LINE" <<<"$agents"; then
		warn "AGENTS.md still describes the starter, not this plugin: write the plugin's own (scripts/rename-plugin.sh → set_agents shows the shape)"
		problems=1
	fi
	while IFS= read -r doc; do
		[[ -n "$doc" ]] || continue
		if ! grep -qF "$doc" <<<"$agents"; then
			warn "$doc is not named in AGENTS.md, so agents will not find it"
			problems=1
		fi
	# Agent docs are docs/{topic}.md; subfolders such as docs/metrics/ hold
	# generated data, not guidance.
	done < <(git ls-tree --name-only "$sha" -- docs/ | grep -E '^docs/[^/]+\.md$' || true)
	while IFS= read -r doc; do
		[[ -n "$doc" ]] || continue
		if ! git cat-file -e "$sha:$doc" 2>/dev/null; then
			warn "AGENTS.md names $doc, which does not exist"
			problems=1
		fi
	done < <(printf '%s\n' "$agents" | grep -oE 'docs/[A-Za-z0-9._/-]+\.md' | sort -u || true)
	[[ "$problems" -eq 1 ]] || ok "AGENTS.md is $lines lines and names every doc in docs/"
	return 0
}

# What a plugin still has of the starter's own (LAUNCH.md → Before 1.0):
# the banner's words, the plug on the stack in the banner and icon, the
# description, and the screenshots. Warnings: a plugin may keep a credit on
# purpose, and only a person writes its own.
check_starter_leftovers() {
	local sha="$1"
	local plugin_header="$2"
	local readme="$3"
	section "Starter leftovers"
	if [[ "$PLUGIN_REPO" = "$STARTER_REPO" ]]; then
		note "this is the starter"
		return 0
	fi
	local problems=0 banner file svg short
	# A missing banner or icon is not a leftover (WordPress.org assets warns).
	banner="$(file_at "$sha" .wordpress-org/banner.svg)"
	if grep -qF "$STARTER_HEADLINE" <<<"$banner" || grep -qF "$STARTER_TAGLINE" <<<"$banner"; then
		warn ".wordpress-org/banner.svg still has the starter's words (Built with AI, A clean start for WordPress plugins): write this plugin's headline and tagline in both words groups, then scripts/build-banner.sh"
		problems=1
	fi
	for file in banner.svg icon.svg; do
		svg="$(file_at "$sha" ".wordpress-org/$file")"
		if grep -qF "$STARTER_PLUG" <<<"$svg"; then
			warn ".wordpress-org/$file still has the starter's plug on the stack: draw this plugin's own mark, then scripts/build-banner.sh"
			problems=1
		fi
	done
	if grep -qF "$STARTER_DESCRIPTION" <<<"$(field "$plugin_header" "Description")"; then
		warn "$MAIN_FILE's Description: is still the starter's: say what this plugin does"
		problems=1
	fi
	short="$(awk 'NR == 1 { next } !h && /^[ \t]*$/ { h = 1; next } h && /^==/ { exit } h && !/^[ \t]*$/ { print; exit }' <<<"$readme")"
	if grep -qF "$STARTER_DESCRIPTION" <<<"$short"; then
		warn "readme.txt's short description is still the starter's: say what this plugin does (150 characters at most)"
		problems=1
	fi
	starter_screenshots "$sha" || problems=1
	[[ "$problems" -eq 1 ]] || ok "no starter banner words, plug, description or screenshots"
	return 0
}

# A file's contents at the ref; nothing when it is not there.
file_at() {
	local sha="$1"
	local path="$2"
	local blob
	blob="$(git rev-parse --verify --quiet "$sha:$path")" || return 0
	git cat-file blob "$blob"
	return 0
}

# Warn for each .wordpress-org/screenshot-N.png that is still the starter's
# file (the same Git blob). Returns 1 when one is.
starter_screenshots() {
	local sha="$1"
	local spec path blob found=0
	for spec in $STARTER_SCREENSHOTS; do
		path=".wordpress-org/${spec%%:*}"
		blob="$(git rev-parse --verify --quiet "$sha:$path")" || blob=""
		if [[ "$blob" = "${spec#*:}" ]]; then
			warn "$path is still the starter's screenshot: show this plugin (and caption it in readme.txt)"
			found=1
		fi
	done
	[[ "$found" -eq 0 ]] || return 1
	return 0
}

# Every plugin keeps two credits in README.md and readme.txt (STANDARDS.md →
# Structure): Built with AI, linking aidevops, and the line starting
# "Made from " that links the starter. Warnings: a person writes them.
check_credits() {
	local sha="$1"
	section "Credits"
	local file text problems=0
	for file in README.md readme.txt; do
		if ! text="$(git show "$sha:$file" 2>/dev/null)"; then
			warn "$file missing"
			problems=1
			continue
		fi
		if ! grep -qF 'aidevops.sh' <<<"$text"; then
			warn "$file has no Built with AI credit linking aidevops (https://aidevops.sh)"
			problems=1
		fi
		if ! grep -qE '^Made from .*https://github\.com/' <<<"$text"; then
			warn "$file has no line starting 'Made from ' with a link to the starter on GitHub"
			problems=1
		fi
	done
	[[ "$problems" -eq 1 ]] || ok "README.md and readme.txt credit aidevops and the starter"
	return 0
}

# Licence (STANDARDS.md → Structure): LICENSE and ATTRIBUTION.txt in Git, SPDX
# lines atop each source file, the GPL notice in the main file, and the
# starter's copyright line in the main file and README.md
# (a plugin's own line goes above it). Warnings: a person writes them.
check_licence() {
	local sha="$1"
	section "Licence"
	local starter="copyright (C) 2026 Marcus Quinn"
	local file text problems=0
	if ! git cat-file -e "$sha:LICENSE" 2>/dev/null; then
		warn "no LICENSE file (the GPL's text; copy the starter's)"
		problems=1
	fi
	if ! git cat-file -e "$sha:ATTRIBUTION.txt" 2>/dev/null; then
		warn "no ATTRIBUTION.txt (the licence's additional terms; scripts/sync-core.sh copies the starter's)"
		problems=1
	fi
	# Every source file has three lines in its header: the licence
	# (SPDX-License-Identifier), the copyright (SPDX-FileCopyrightText; the
	# main file's is in its "Copyright (C)" lines) and the pointer to
	# ATTRIBUTION.txt. Each is checked on its own.
	local head no_licence=() no_copyright=() no_pointer=() no_provenance=()
	while IFS= read -r file; do
		head="$(git show "$sha:$file" | sed -n 1,60p)"
		grep -qF 'SPDX-License-Identifier:' <<<"$head" || no_licence+=("$file")
		grep -Eq 'SPDX-FileCopyrightText:|Copyright \(C\) ' <<<"$head" || no_copyright+=("$file")
		grep -qF 'ATTRIBUTION.txt' <<<"$head" || no_pointer+=("$file")
		grep -Eq 'Provenance:[[:space:]]*wpas-[0-9a-f]{16}' <<<"$head" || no_provenance+=("$file")
	done < <(git ls-tree -r --name-only "$sha" | grep -E '\.(php|js|css|sh)$' | grep -Ev '^(vendor|node_modules|dist)/|\.min\.(js|css)$')
	if [[ "${#no_provenance[@]}" -gt 0 ]]; then
		warn "${#no_provenance[@]} source file(s) without a Provenance line at the top (scripts/provenance.sh stamp adds it): ${no_provenance[*]}"
		problems=1
	fi
	# A plugin's own ID is in its main file; a plugin made from the starter
	# has one of its own, not the starter's.
	local main_id
	main_id="$(git show "$sha:$MAIN_FILE" 2>/dev/null | sed -n 1,60p | sed -nE 's/.*Provenance:[[:space:]]*(wpas-[0-9a-f]{16}).*/\1/p' || true)"
	if [[ -z "$main_id" ]]; then
		warn "$MAIN_FILE has no Provenance ID (scripts/provenance.sh stamp gives the plugin its own)"
		problems=1
	elif [[ "$PLUGIN_REPO" != "$STARTER_REPO" ]] && [[ "$main_id" = "$STARTER_PROVENANCE" ]]; then
		warn "$MAIN_FILE has the starter's Provenance ID, not this plugin's own (scripts/provenance.sh stamp)"
		problems=1
	fi
	if [[ "${#no_licence[@]}" -gt 0 ]]; then
		warn "${#no_licence[@]} source file(s) without SPDX-License-Identifier at the top: ${no_licence[*]}"
		problems=1
	fi
	if [[ "${#no_copyright[@]}" -gt 0 ]]; then
		warn "${#no_copyright[@]} source file(s) without a copyright line (SPDX-FileCopyrightText) at the top: ${no_copyright[*]}"
		problems=1
	fi
	if [[ "${#no_pointer[@]}" -gt 0 ]]; then
		warn "${#no_pointer[@]} source file(s) without the pointer to ATTRIBUTION.txt at the top: ${no_pointer[*]}"
		problems=1
	fi
	text="$(git show "$sha:$MAIN_FILE")"
	if ! grep -qF 'GNU General Public License' <<<"$text"; then
		warn "$MAIN_FILE has no GPL notice in its header comment"
		problems=1
	fi
	# A line starting "Copyright (C) " is the plugin's own (in the starter,
	# the starter's line is its own); "Parts copyright" is not.
	for file in "$MAIN_FILE" README.md; do
		text="$(git show "$sha:$file" 2>/dev/null || true)"
		if ! grep -Eq '^[[:space:]*]*Copyright \(C\) ' <<<"$text"; then
			warn "$file has no copyright line of its own ('Copyright (C) year owner'), above the starter's"
			problems=1
		fi
		if ! grep -qiF "$starter" <<<"$text"; then
			warn "$file has no line with the starter's 'Copyright (C) 2026 Marcus Quinn'; keep it below your own"
			problems=1
		fi
	done
	[[ "$problems" -eq 1 ]] || ok "LICENSE, ATTRIBUTION.txt, SPDX and Provenance lines, the GPL notice, and both copyright lines (the plugin's and the starter's) are present"
	return 0
}

# README.md ends the same in every plugin (STANDARDS.md → Structure): Built
# with AI, License, then the aidevops-managed Star History and Built with
# aidevops sections, last. managed-readme-helper.sh sync writes that block
# with its chart and the workflow that refreshes it. Warnings: a person, or
# aidevops, writes them.
check_readme_ending() {
	local sha="$1"
	section "README.md ending"
	local text order file problems=0
	# A missing README.md already warns under Credits; read it as empty.
	text="$(git show "$sha:README.md" 2>/dev/null || :)"
	# The line numbers of the four markers and of the managed block's two
	# headings, and the last line that is not blank (so nothing follows the
	# block's end). A heading inside the block wins over an earlier one of
	# the same name elsewhere; with none inside, the first anywhere is kept
	# so the check below can say it is outside the block.
	order="$(awk '
		$0 == "## Built with AI" && !b { b = NR }
		$0 == "## License" && !l { l = NR }
		$0 == "<!-- aidevops:managed-readme:start -->" && !s { s = NR; inside = 1 }
		$0 == "<!-- aidevops:managed-readme:end -->" { e = NR; inside = 0 }
		$0 == "## Star History" { if (inside && !hi) hi = NR; if (!ho) ho = NR }
		$0 == "## Built with aidevops" { if (inside && !ai) ai = NR; if (!ao) ao = NR }
		NF { last = NR }
		END { printf "%d %d %d %d %d %d %d", b, l, s, e, last, (hi ? hi : ho), (ai ? ai : ao) }
	' <<<"$text")"
	local built licence start end last stars credit
	read -r built licence start end last stars credit <<<"$order"
	if ((built == 0 || licence == 0 || built > licence)); then
		warn "README.md has no '## Built with AI' section followed by '## License'"
		problems=1
	fi
	if ((start == 0 || end <= start)); then
		warn "README.md has no aidevops-managed Star History and Built with aidevops sections (managed-readme-helper.sh sync --repo $PLUGIN_REPO --root .)"
		problems=1
	elif ((start < licence || end != last)); then
		warn "README.md's aidevops-managed sections are not last, after '## License'"
		problems=1
	fi
	# The block keeps both headings between its markers, Star History
	# first: a hand edit inside the block, or a broken helper run, can keep
	# the markers and lose or move a heading.
	if ((start > 0 && end > start)); then
		local entry line heading
		local sync="managed-readme-helper.sh sync --repo $PLUGIN_REPO --root ."
		for entry in "$stars:## Star History" "$credit:## Built with aidevops"; do
			line="${entry%%:*}"
			heading="${entry#*:}"
			if ((line == 0)); then
				warn "README.md's aidevops-managed block has no '$heading' heading ($sync)"
				problems=1
			elif ((line < start || line > end)); then
				warn "README.md's '$heading' heading is outside its aidevops-managed block ($sync)"
				problems=1
			fi
		done
		if ((stars > start && stars < end && credit > start && credit < end && credit < stars)); then
			warn "README.md's '## Built with aidevops' heading comes before '## Star History' ($sync)"
			problems=1
		fi
	fi
	for file in docs/assets/star-history.svg .github/workflows/star-history.yml; do
		if ! git cat-file -e "$sha:$file" 2>/dev/null; then
			warn "no $file (managed-readme-helper.sh sync writes it)"
			problems=1
		fi
	done
	[[ "$problems" -eq 1 ]] || ok "README.md ends with Built with AI, License, Star History and Built with aidevops"
	return 0
}

# Every plugin except SEO Pro Stack recommends it in README.md only, with a
# line starting "Works well with " (STANDARDS.md → Structure). readme.txt
# never mentions it: WordPress.org reviewers check it for promotion.
check_recommendation() {
	local sha="$1"
	section "Recommendation"
	if [[ "$SLUG" = "seoprostack" ]]; then
		ok "SEO Pro Stack does not recommend itself"
		return 0
	fi
	local file text problems=0
	for file in README.md readme.txt; do
		# Missing files already warn under Credits; read them as empty here.
		text="$(git show "$sha:$file" 2>/dev/null || true)"
		case "$file" in
		README.md)
			if ! grep -qE '^Works well with .*github\.com/wpallstars/seoprostack' <<<"$text"; then
				warn "README.md has no line starting 'Works well with ' linking SEO Pro Stack (https://github.com/wpallstars/seoprostack)"
				problems=1
			fi
			;;
		*)
			if grep -qiE 'seo ?pro ?stack' <<<"$text"; then
				warn "$file mentions SEO Pro Stack; keep the recommendation in README.md only"
				problems=1
			fi
			;;
		esac
	done
	[[ "$problems" -eq 1 ]] || ok "README.md recommends SEO Pro Stack; readme.txt does not"
	return 0
}

# README.md's badges block is the starter's three rows (STANDARDS.md →
# Structure; scripts/readme-badges.sh writes it). Warnings: GitHub shows a
# split row or a tall chart beside badges as misaligned rows, and
# requirement badges that disagree with readme.txt mislead.
check_badges() {
	local sha="$1"
	local readme="$2"
	section "README badges"
	if [[ -z "$PLUGIN_REPO" ]]; then
		note "no GitHub Plugin URI header: badges not checked"
		return 0
	fi
	local text block expected problems=0 rows
	text="$(file_at "$sha" README.md)"
	if ! grep -qxF "$PLUGIN_BADGES_START" <<<"$text"; then
		warn "README.md has no badges block under its title (scripts/readme-badges.sh writes one between $PLUGIN_BADGES_START and $PLUGIN_BADGES_END)"
		return 0
	fi
	block="$(plugin_badges_current <<<"$text")"
	expected="$(plugin_badges "$PLUGIN_REPO" "$readme" "$(plugin_badge_services "$block")" "$(plugin_badge_codacy "$block")")"
	if [[ "$block" = "$expected" ]]; then
		ok "README.md badges block: status, requirements (as in readme.txt) and size, languages chart"
		return 0
	fi
	if grep -qF '<!--' <<<"$(sed 1d <<<"$block")"; then
		warn "README.md's badges block has a comment after its first line, which splits a row on GitHub"
		problems=1
	fi
	rows="$(awk '/^[[:space:]]*$/ { gap = 1; next } /<!--/ { next } { if (gap || !n) n++; gap = 0 } END { print n + 0 }' <<<"$block")"
	if [[ "$rows" -gt 3 ]]; then
		warn "README.md's badges block has $rows rows (a blank line starts a row); keep three: status, requirements and size, the languages chart"
		problems=1
	fi
	badge_tall_images "$sha" "$block" || problems=1
	badge_requirements "$block" "$readme" || problems=1
	if [[ "$problems" -eq 0 ]]; then
		warn "README.md's badges block differs from the starter's three rows (STANDARDS.md → Structure)"
	fi
	note "scripts/readme-badges.sh rewrites the block (--check shows it)"
	return 0
}

# Warn for a picture in the badges block that is taller than a badge (from
# its SVG's height) unless it is alone in the last row. Returns 1 when one is.
badge_tall_images() {
	local sha="$1"
	local block="$2"
	local last found=0 row path count svg height
	# Each picture from this plugin's files as "row path", rows counted as
	# GitHub's paragraphs.
	local pictures
	pictures="$(awk '/^[[:space:]]*$/ { gap = 1; next } /<!--/ { next }
		{ if (gap || !n) n++; gap = 0
		  if (match($0, /^\[!\[[^]]*\]\([^)]+\)/)) {
			s = substr($0, RSTART, RLENGTH); sub(/^\[!\[[^]]*\]\(/, "", s); sub(/\)$/, "", s)
			print n " " s
		  } }' <<<"$block")"
	last="$(awk '/^[[:space:]]*$/ { gap = 1; next } /<!--/ { next } { if (gap || !n) n++; gap = 0 } END { print n + 0 }' <<<"$block")"
	while read -r row path; do
		# Only pictures in the repository have a height to read.
		if [[ -z "$path" ]] || [[ "$path" == http* ]]; then
			continue
		fi
		# Here-strings, not a pipe: sed stops at the first <svg (pipefail).
		svg="$(file_at "$sha" "$path")"
		height="$(sed -nE '/<svg/{s/.*<svg[^>]* height="([0-9]+).*/\1/p;q;}' <<<"$svg")"
		if [[ -z "$height" ]] || [[ "$height" -le 30 ]]; then
			continue
		fi
		count="$(grep -c "^$row " <<<"$pictures" || true)"
		if [[ "$row" != "$last" ]] || [[ "$count" -gt 1 ]]; then
			warn "$path is $height px high, so the badges beside it misalign: put it alone in the badges block's last row"
			found=1
		fi
	done <<<"$pictures"
	[[ "$found" -eq 0 ]] || return 1
	return 0
}

# Warn when a requirement badge says another version than readme.txt's
# header. Returns 1 when one does.
badge_requirements() {
	local block="$1"
	local readme="$2"
	local spec label key pattern shown want found=0
	for spec in 'Requires WordPress|Requires at least|badge/WordPress-([0-9.]+)%2B' \
		'Tested up to|Tested up to|badge/tested%20up%20to-([0-9.]+)-' \
		'Requires PHP|Requires PHP|badge/PHP-([0-9.]+)%2B'; do
		IFS='|' read -r label key pattern <<<"$spec"
		shown=""
		if [[ "$block" =~ $pattern ]]; then
			shown="${BASH_REMATCH[1]}"
		fi
		want="$(field "$readme" "$key")"
		if [[ "$shown" != "$want" ]] && [[ -n "$shown" ]]; then
			warn "README.md's $label badge says $shown, readme.txt's $key: says ${want:-nothing}"
			found=1
		fi
	done
	[[ "$found" -eq 0 ]] || return 1
	return 0
}

check_git() {
	local ref="$1"
	local sha="$2"
	local version="$3"
	section "Git"
	local tag_sha
	if tag_sha="$(git rev-parse --verify --quiet "refs/tags/v$version^{commit}")"; then
		if [[ "$tag_sha" = "$sha" ]]; then ok "tag v$version is this commit"; else warn "tag v$version exists on another commit (${tag_sha:0:12}); bump the version"; fi
	else
		note "no tag v$version yet"
	fi
	local message
	message="$(git log -1 --format=%B "$sha")"
	if printf '%s\n' "$message" | grep -Ei '\[(skip ci|ci skip|no ci|skip actions|actions skip)\]' >/dev/null ||
		git log -1 --format='%(trailers:only,unfold)' "$sha" | grep -Ei '^skip-checks:[[:space:]]*true[[:space:]]*$' >/dev/null; then
		message="$ref is a CI-skipping commit: a tag on it does not start the Release workflow; tag the release PR's merge commit instead"
		if [[ "$tag_sha" = "$sha" ]]; then
			err "$message"
		else
			warn "$message"
		fi
	fi
	local main_sha
	if main_sha="$(git rev-parse --verify --quiet "refs/remotes/origin/main^{commit}")"; then
		if git merge-base --is-ancestor "$sha" "$main_sha"; then ok "$ref is on origin/main"; else note "$ref is not on origin/main yet; release only from main"; fi
	fi
	if [[ "$ref" = "HEAD" ]] && [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
		note "uncommitted changes are not checked (the build comes from HEAD)"
	fi
	return 0
}

main() {
	local ref="HEAD"
	local strict=0
	local arg
	while [[ $# -gt 0 ]]; do
		arg="$1"
		local value="${2:-}"
		case "$arg" in
		--ref)
			[[ $# -ge 2 ]] || die "--ref needs a value"
			ref="$value"
			shift
			;;
		--from)
			[[ $# -ge 2 ]] || die "--from needs a value"
			CORE_CHECK_ARGS=(--check --from "$value")
			shift
			;;
		--offline) OFFLINE=1 ;;
		--strict) strict=1 ;;
		--no-docker) USE_DOCKER=0 ;;
		-h | --help)
			usage
			return 0
			;;
		*) die "unknown argument: $arg" ;;
		esac
		shift
	done

	local root sha
	root="$(git rev-parse --show-toplevel)" || die "run this inside a checkout of the plugin"
	cd "$root"
	sha="$(git rev-parse --verify --quiet "$ref^{commit}")" || die "not a commit: $ref"
	plugin_identity "$sha" || die "cannot tell which plugin this is at $ref"
	SLUG="$PLUGIN_SLUG"
	MAIN_FILE="$PLUGIN_MAIN_FILE"
	VERSION_CONSTANT="${PLUGIN_CONST}_VERSION"
	UPDATER_FILES="$(plugin_wporg_only "$sha")"
	WPORG_LINK_TEXTS="$(git show "$sha:.wporg-links" 2>/dev/null | sed -e 's/\r$//' -e '/^[[:space:]]*#/d' -e '/^[[:space:]]*$/d' | cut -f1 || true)"

	trap cleanup EXIT
	TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/$SLUG-preflight.XXXXXX")"

	local main_php readme plugin_header
	main_php="$(git show "$sha:$MAIN_FILE")"
	readme="$(git show "$sha:readme.txt")" || die "readme.txt missing at $ref"
	if git cat-file -e "$sha:changelog.txt" 2>/dev/null; then
		CHANGELOG_TXT="$(git show "$sha:changelog.txt")"
	fi
	plugin_header="$(printf '%s\n' "$main_php" | sed -n '1,/\*\//p')"

	printf '%s preflight: %s (%s)\n' "$PLUGIN_NAME" "$ref" "${sha:0:12}"
	VERSION=""
	check_versions "$plugin_header" "$readme" "$main_php"
	check_readme_version "$sha" "$VERSION"
	check_readme "$readme" "$plugin_header" "$VERSION"
	check_wporg "$readme" "$plugin_header"
	check_wporg_assets "$sha" "$readme"

	local zips github_zip wporg_zip
	zips="$("$root/scripts/build-release.sh" --ref "$sha" --out "$TMP_DIR/dist" --quiet)" || die "build failed"
	github_zip="$(printf '%s\n' "$zips" | sed -n 1p)"
	wporg_zip="$(printf '%s\n' "$zips" | sed -n 2p)"
	check_builds "$github_zip" "$wporg_zip" "$VERSION"
	if [[ -f "$SCRIPT_DIR/sync-core.sh" ]]; then
		check_core_files
	fi
	check_core_class_names "$sha"
	check_agent_docs "$sha"
	check_starter_leftovers "$sha" "$plugin_header" "$readme"
	check_credits "$sha"
	check_licence "$sha"
	check_recommendation "$sha"
	check_readme_ending "$sha"
	check_badges "$sha" "$readme"
	check_git "$ref" "$sha" "$VERSION"

	printf '\n%s error(s), %s warning(s).\n' "$ERRORS" "$WARNINGS"
	if [[ "$ERRORS" -gt 0 ]]; then
		printf 'Not ready: fix the errors.\n'
		return 1
	fi
	if [[ "$strict" -eq 1 ]] && [[ "$WARNINGS" -gt 0 ]]; then
		printf 'Not ready (--strict): resolve or accept the warnings.\n'
		return 1
	fi
	printf 'Next: scripts/plugin-check.sh (Plugin Check on both zips).\n'
	return 0
}

main "$@"
