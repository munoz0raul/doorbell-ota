# gtk+3-native ships wrapped helper tools (gtk-update-icon-cache,
# gtk-encode-symbolic-svg): a shell wrapper that sets GDK_PIXBUF_MODULE_FILE and
# execs the renamed real binary ".real". In this oe-core the ".real" binaries
# land in the native sysroot WITHOUT the execute bit (mode 0644), so the image's
# do_rootfs "update_gtk_icon_cache" postinstall intercept dies with exit 126
# ("gtk-update-icon-cache.real: Permission denied") and the whole image fails.
#
# This is deterministic (the 0644 is baked into the populate_sysroot sstate), so
# a plain chmod of a built tree would not survive a clean rebuild. Restore the
# exec bit in SYSROOT_PREPROCESS so the corrected perms become part of the
# gtk+3-native sstate itself. Native-only; the target package is unaffected.
SYSROOT_PREPROCESS_FUNCS:append:class-native = " doorbell_fix_gtk_native_wrapper_perms"
doorbell_fix_gtk_native_wrapper_perms() {
    for f in gtk-update-icon-cache.real gtk-encode-symbolic-svg.real; do
        if [ -e "${SYSROOT_DESTDIR}${bindir}/$f" ]; then
            chmod 0755 "${SYSROOT_DESTDIR}${bindir}/$f"
        fi
    done
}
