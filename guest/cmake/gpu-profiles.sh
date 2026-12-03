# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

guest_gpu_profiles() {
    case "$1" in
        multi) printf '%s\n' nouveau nvidia amd intel ;;
        multi-open) printf '%s\n' nouveau amd intel ;;
        nvidia|amd|intel|nouveau|none) printf '%s\n' "$1" ;;
        *) return 1 ;;
    esac
}
