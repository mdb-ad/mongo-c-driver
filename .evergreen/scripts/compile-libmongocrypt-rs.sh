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

  # Check out the Rust rewrite.
  declare rs_dir
  if [[ -n "${LIBMONGOCRYPT_RS_DIR:-}" ]]; then
    rs_dir="${LIBMONGOCRYPT_RS_DIR}"
  else
    declare -r ref="${LIBMONGOCRYPT_RS_REF:-main}"
    rs_dir="$(pwd)/libmongocrypt-rs"
    git clone --depth=1 -q https://github.com/mdb-ad/libmongocrypt-rs \
      --branch "${ref:?}" "${rs_dir}" || return 1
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

  declare lib_suffix dylib_name
  case "${OSTYPE}" in
    darwin*)
      lib_suffix="dylib"
      dylib_name="libmongocrypt.0.dylib"
      ;;
    linux*)
      lib_suffix="so"
      dylib_name="libmongocrypt.so.0"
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

  # Replace the C library with the Rust build. On macOS, rewrite the install
  # ID so test binaries (which record it at link time) can load the library
  # without an rpath entry.
  if [[ "${lib_suffix}" == "dylib" ]]; then
    install_name_tool -id "${install_dir}/lib/${dylib_name}" "${rs_lib}" || return 1
  fi
  cp "${rs_lib}" "${install_dir}/lib/${dylib_name}" || return 1

  echo "libmongocrypt-rs substituted in ${install_dir}/lib"
}

compile_libmongocrypt_rs "${@}"
