# Download locations for every source archive Camp builds or bundles.
# Sourced by scripts/build-stack.sh and scripts/verify-stack-sources.sh after
# stack/versions.env, which pins each version and its SHA-256.
# shellcheck shell=bash

CAMP_SOURCE_IDS=(
  bison openssl apr apr-util pcre2 libpng libjpeg freetype libzip httpd
  icu onig php perl mariadb proftpd phpmyadmin
)

# camp_source ID sets SOURCE_URL, SOURCE_FILE (name in the download cache)
# and SOURCE_SHA256 (the pinned digest, empty when not pinned yet).
camp_source() {
  case "$1" in
    bison)
      SOURCE_FILE="bison-${BISON_VERSION}.tar.gz"
      SOURCE_URL="https://ftp.gnu.org/gnu/bison/$SOURCE_FILE"
      SOURCE_SHA256="${BISON_SHA256:-}" ;;
    openssl)
      SOURCE_FILE="openssl-${OPENSSL_VERSION}.tar.gz"
      SOURCE_URL="https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/$SOURCE_FILE"
      SOURCE_SHA256="${OPENSSL_SHA256:-}" ;;
    apr)
      SOURCE_FILE="apr-${APR_VERSION}.tar.gz"
      SOURCE_URL="https://archive.apache.org/dist/apr/$SOURCE_FILE"
      SOURCE_SHA256="${APR_SHA256:-}" ;;
    apr-util)
      SOURCE_FILE="apr-util-${APR_UTIL_VERSION}.tar.gz"
      SOURCE_URL="https://archive.apache.org/dist/apr/$SOURCE_FILE"
      SOURCE_SHA256="${APR_UTIL_SHA256:-}" ;;
    pcre2)
      SOURCE_FILE="pcre2-${PCRE2_VERSION}.tar.gz"
      SOURCE_URL="https://github.com/PCRE2Project/pcre2/releases/download/pcre2-${PCRE2_VERSION}/$SOURCE_FILE"
      SOURCE_SHA256="${PCRE2_SHA256:-}" ;;
    libpng)
      SOURCE_FILE="libpng-${LIBPNG_VERSION}.tar.gz"
      SOURCE_URL="https://github.com/pnggroup/libpng/archive/refs/tags/v${LIBPNG_VERSION}.tar.gz"
      SOURCE_SHA256="${LIBPNG_SHA256:-}" ;;
    libjpeg)
      SOURCE_FILE="libjpeg-turbo-${LIBJPEG_VERSION}.tar.gz"
      SOURCE_URL="https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/${LIBJPEG_VERSION}/$SOURCE_FILE"
      SOURCE_SHA256="${LIBJPEG_SHA256:-}" ;;
    freetype)
      SOURCE_FILE="freetype-${FREETYPE_VERSION}.tar.xz"
      SOURCE_URL="https://download.savannah.gnu.org/releases/freetype/$SOURCE_FILE"
      SOURCE_SHA256="${FREETYPE_SHA256:-}" ;;
    libzip)
      SOURCE_FILE="libzip-${LIBZIP_VERSION}.tar.gz"
      SOURCE_URL="https://github.com/nih-at/libzip/archive/refs/tags/v${LIBZIP_VERSION}.tar.gz"
      SOURCE_SHA256="${LIBZIP_SHA256:-}" ;;
    httpd)
      SOURCE_FILE="httpd-${HTTPD_VERSION}.tar.gz"
      SOURCE_URL="https://archive.apache.org/dist/httpd/$SOURCE_FILE"
      SOURCE_SHA256="${HTTPD_SHA256:-}" ;;
    icu)
      SOURCE_FILE="icu4c-${ICU_VERSION//./_}-src.tgz"
      SOURCE_URL="https://github.com/unicode-org/icu/releases/download/release-${ICU_VERSION//./-}/$SOURCE_FILE"
      SOURCE_SHA256="${ICU_SHA256:-}" ;;
    onig)
      SOURCE_FILE="onig-${ONIG_VERSION}.tar.gz"
      SOURCE_URL="https://github.com/kkos/oniguruma/releases/download/v${ONIG_VERSION}/$SOURCE_FILE"
      SOURCE_SHA256="${ONIG_SHA256:-}" ;;
    php)
      SOURCE_FILE="php-${PHP_VERSION}.tar.gz"
      SOURCE_URL="https://www.php.net/distributions/$SOURCE_FILE"
      SOURCE_SHA256="${PHP_SHA256:-}" ;;
    perl)
      SOURCE_FILE="perl-${PERL_VERSION}.tar.gz"
      SOURCE_URL="https://www.cpan.org/src/5.0/$SOURCE_FILE"
      SOURCE_SHA256="${PERL_SHA256:-}" ;;
    mariadb)
      SOURCE_FILE="mariadb-${MARIADB_VERSION}.tar.gz"
      SOURCE_URL="https://archive.mariadb.org/mariadb-${MARIADB_VERSION}/source/$SOURCE_FILE"
      SOURCE_SHA256="${MARIADB_SHA256:-}" ;;
    proftpd)
      SOURCE_FILE="proftpd-${PROFTPD_VERSION}.tar.gz"
      SOURCE_URL="https://github.com/proftpd/proftpd/archive/refs/tags/v${PROFTPD_VERSION}.tar.gz"
      SOURCE_SHA256="${PROFTPD_SHA256:-}" ;;
    phpmyadmin)
      SOURCE_FILE="phpmyadmin-${PHPMYADMIN_VERSION}.tar.xz"
      SOURCE_URL="https://files.phpmyadmin.net/phpMyAdmin/${PHPMYADMIN_VERSION}/phpMyAdmin-${PHPMYADMIN_VERSION}-all-languages.tar.xz"
      SOURCE_SHA256="${PHPMYADMIN_SHA256:-}" ;;
    *)
      echo "Unknown Camp source '$1'." >&2
      return 1 ;;
  esac
}

# Prints the SHA-256 of a file on macOS (shasum) or Linux (sha256sum).
camp_sha256() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{ print $1 }'
  else
    sha256sum "$1" | awk '{ print $1 }'
  fi
}

# camp_verify_source FILE EXPECTED NAME succeeds only when FILE hashes to
# EXPECTED. An unpinned source fails too, so a version bump cannot ship an
# archive nobody checked.
camp_verify_source() {
  local file="$1" expected="$2" name="$3" actual
  actual="$(camp_sha256 "$file")"
  if [[ -z "$expected" ]]; then
    echo "No SHA-256 is pinned for $name in stack/versions.env. Its digest is $actual; check it against the upstream release before pinning it." >&2
    return 1
  fi
  if [[ "$actual" != "$expected" ]]; then
    echo "SHA-256 mismatch for $name: expected $expected, got $actual." >&2
    return 1
  fi
}
