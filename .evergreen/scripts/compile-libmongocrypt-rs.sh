#!/usr/bin/env bash

# Substitute the experimental Rust rewrite of libmongocrypt (libmongocrypt-rs)
# for the C libmongocrypt for In-Use Encryption testing.
#
# The Rust project builds a drop-in `libmongocrypt` dynamic library with a
# compatible public API. This script first installs the C libmongocrypt as
# usual (headers, package config and C library), then overwrites the dynamic
# library with the Rust build, leaving the headers and find_package() flow
# untouched.
#
# Inputs:
#   ${1}: path to the CMake binary
#   ${2}: absolute path to the mongoc (driver) source directory
#   ${3}: absolute path to the driver install prefix
# Env:
#   LIBMONGOCRYPT_RS_DIR: path to an existing libmongocrypt-rs checkout to
#     build in-place. If unset, the project is shallow-cloned from GitHub.
#   LIBMONGOCRYPT_RS_REF: git branch/tag to clone (default: main). Only used
#     when LIBMONGOCRYPT_RS_DIR is unset.
#   LIBMONGOCRYPT_RS_CARGO: cargo binary to use (default: cargo on PATH).
#
# Only POSIX systems (macOS / Linux) are supported.

compile_libmongocrypt_rs() {
  declare -r cmake_binary="${1:?"missing path to CMake binary"}"
  shift
  declare -r mongoc_dir="${1:?"missing path to mongoc directory"}"
  shift
  declare -r install_dir="${1:?"missing path to install directory"}"
  shift

  # Install the C libmongocrypt normally: it provides the public headers and
  # the mongocrypt CMake package that find_package(mongocrypt) consumes.
  # Only the library itself is later replaced below.
  # shellcheck source=.evergreen/scripts/compile-libmongocrypt.sh
  "$(dirname "${BASH_SOURCE[0]}")/compile-libmongocrypt.sh" \
    "${cmake_binary}" "${mongoc_dir}" "${install_dir}" || return 1

  # Check out the Rust rewrite. Prefer a local checkout; otherwise download
  # the GitHub source tarball directly. (Git clones are avoided on Evergreen
  # hosts: the agents rewrite GitHub URLs with task-scoped credentials that
  # cannot read repositories outside the mongodb org, causing git to attempt
  # an interactive username prompt and fail.)
  #
  # The repository may be private: set LIBMONGOCRYPT_RS_TOKEN to a GitHub
  # token with 'contents:read' access to mdb-ad/libmongocrypt-rs.
  declare rs_dir
  if [[ -n "${LIBMONGOCRYPT_RS_DIR:-}" ]]; then
    rs_dir="${LIBMONGOCRYPT_RS_DIR}"
  else
    declare -r ref="${LIBMONGOCRYPT_RS_REF:-main}"
    rs_dir="$(pwd)/libmongocrypt-rs"
    mkdir "${rs_dir}" || return 1

    declare -a curl_flags=(--proto '=https' --tlsv1.2 -sfL)
    if [[ -n "${LIBMONGOCRYPT_RS_TOKEN:-}" ]]; then
      curl_flags+=(-H "Authorization: token ${LIBMONGOCRYPT_RS_TOKEN}")
    fi

    curl "${curl_flags[@]}" \
      "https://github.com/mdb-ad/libmongocrypt-rs/archive/${ref:?}.tar.gz" |
      tar -xz --strip-components=1 -C "${rs_dir}" || {
      echo "Failed to download mdb-ad/libmongocrypt-rs '${ref}' tarball." >&2
      echo "If the repository is private, set LIBMONGOCRYPT_RS_TOKEN to a" >&2
      echo "GitHub token with 'contents:read' access, or set LIBMONGOCRYPT_RS_DIR." >&2
      return 1
    }
  fi
  declare -r rs_dir

  declare -r cargo="${LIBMONGOCRYPT_RS_CARGO:-cargo}"

  if [[ ! -f "${rs_dir}/Cargo.toml" ]]; then
    echo "libmongocrypt-rs checkout not found at '${rs_dir}'" >&2
    return 1
  fi

  # Build hosts may not have a Rust toolchain installed. Bootstrap rustup
  # with the default stable toolchain if cargo is unavailable.
  if ! command -v "${cargo}" >/dev/null 2>&1; then
    if [[ ! -x "${HOME}/.cargo/bin/cargo" ]]; then
      echo "cargo not found; installing rustup..."
      curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs |
        sh -s -- -y --default-toolchain stable --profile minimal || return 1
    fi
    export PATH="${HOME}/.cargo/bin:${PATH}"
  fi

  # Build the Rust cdylib ("libmongocrypt.dylib" / ".so").
  (cd "${rs_dir}" && cargo build --release --locked) || return 1

  declare lib_suffix
  case "${OSTYPE}" in
    darwin*)
      lib_suffix="dylib"
      ;;
    linux*)
      lib_suffix="so"
      ;;
    *)
      echo "Unsupported OSTYPE '${OSTYPE}' for libmongocrypt-rs" >&2
      return 1
      ;;
  esac

  declare -r rs_lib="${rs_dir}/target/release/libmongocrypt.${lib_suffix:?}"
  if [[ ! -f "${rs_lib}" ]]; then
    echo "Rust build did not produce '${rs_lib}'" >&2
    return 1
  fi

  # Locate the C-installed shared library (macOS: lib/, Linux: lib64/ with
  # versioned symlinks) and overwrite it in place. The installed headers,
  # symlinks and CMake package config all keep pointing at the same paths.
  declare real_lib
  if [[ "${lib_suffix}" == "dylib" ]]; then
    real_lib="$(readlink -f "${install_dir}/lib/libmongocrypt.dylib")" || return 1
  else
    real_lib="$(readlink -f "${install_dir}/lib64/libmongocrypt.so")" || return 1
  fi
  if [[ ! -f "${real_lib}" ]]; then
    echo "C libmongocrypt shared library not found in '${install_dir}'" >&2
    return 1
  fi
  cp "${rs_lib}" "${real_lib}" || return 1

  # On macOS, rewrite the install ID so test binaries (which record it at
  # link time) can load the library without an rpath entry.
  if [[ "${lib_suffix}" == "dylib" ]]; then
    install_name_tool -id "${real_lib}" "${real_lib}" || return 1
  fi

  echo "libmongocrypt-rs substituted in ${real_lib}"
}

compile_libmongocrypt_rs "${@}"
