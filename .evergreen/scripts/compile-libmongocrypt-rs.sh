#!/usr/bin/env bash

# Substitute the experimental Rust rewrite of libmongocrypt (libmongocrypt-rs)
# for the C libmongocrypt normally installed for In-Use Encryption testing.
#
# The Rust project builds a drop-in `libmongocrypt` dynamic library with a
# compatible public API. This script stages its headers and library into the
# driver's `${install_dir}` and installs a minimal `mongocrypt-config.cmake`
# so that the driver's `find_package (mongocrypt)` succeeds against it.
#
# Inputs:
#   ${1}: path to the CMake binary
#   ${2}: absolute path to the mongoc (driver) source directory
#   ${3}: absolute path to the driver install prefix
# Env:
#   LIBMONGOCRYPT_RS_DIR: path to the libmongocrypt-rs checkout.
#     Defaults to a sibling of the driver checkout.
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

  declare -r rs_dir="${LIBMONGOCRYPT_RS_DIR:-$(dirname "${mongoc_dir}")/libmongocrypt-rs}"
  declare -r cargo="${LIBMONGOCRYPT_RS_CARGO:-cargo}"

  if [[ ! -f "${rs_dir}/Cargo.toml" ]]; then
    echo "libmongocrypt-rs checkout not found at '${rs_dir}'" >&2
    echo "Set LIBMONGOCRYPT_RS_DIR to its path." >&2
    return 1
  fi

  # Build the Rust cdylib ("libmongocrypt.dylib" / ".so").
  cd "${rs_dir}" || return 1
  "${cargo}" build --release || return 1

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

  # Stage headers and the library into the driver install prefix, mirroring a
  # `cmake --install` of C libmongocrypt.
  mkdir -p "${install_dir}/include" || return 1
  cp -R "${rs_dir}/install/include/mongocrypt" "${install_dir}/include/" || return 1
  mkdir -p "${install_dir}/lib" || return 1
  cp "${rs_lib}" "${install_dir}/lib/${dylib_name}" || return 1
  if [[ "${lib_suffix}" == "dylib" ]]; then
    ln -sf "${dylib_name}" "${install_dir}/lib/libmongocrypt.dylib" || return 1
    # Test binaries record the library's install name; make it an absolute
    # path inside the install prefix so they can load it without rpath.
    install_name_tool -id "${install_dir}/lib/${dylib_name}" "${install_dir}/lib/${dylib_name}" || return 1
  else
    ln -sf "${dylib_name}" "${install_dir}/lib/libmongocrypt.so" || return 1
  fi

  # Provide a minimal mongocrypt package so `find_package (mongocrypt)` finds
  # the Rust library instead of a C build. `install_dir` is already on
  # CMAKE_PREFIX_PATH (see compile-unix.sh). The Rust library is
  # self-contained: it does not dynamically depend on libbson or
  # kms-message, so no find_dependency() calls are needed.
  declare -r config_dir="${install_dir}/lib/cmake/mongocrypt"
  mkdir -p "${config_dir}" || return 1
  cat >"${config_dir}/mongocrypt-config.cmake" <<EOF || return 1
# Minimal package config for the libmongocrypt-rs substitution build.
# Installed by .evergreen/scripts/compile-libmongocrypt-rs.sh
set (mongocrypt_VERSION "1.21.5")

if (NOT TARGET mongo::mongocrypt)
  add_library (mongo::mongocrypt SHARED IMPORTED)
  set_target_properties (mongo::mongocrypt PROPERTIES
    IMPORTED_LOCATION "\${CMAKE_CURRENT_LIST_DIR}/../../../lib/${dylib_name}"
    INTERFACE_INCLUDE_DIRECTORIES "\${CMAKE_CURRENT_LIST_DIR}/../../../include")
endif ()
EOF

  echo "libmongocrypt-rs staged in ${install_dir}"
}

compile_libmongocrypt_rs "${@}"
