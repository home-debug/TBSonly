# kernel-patches.sh
# Sourced by install_tbsdtv-smart.
# Versioned together with the main script (date_HHMM, see --version).
# Add new patches here when compilation fails on a new kernel version.
#
# Available functions (defined in main script):
#   apply_sed_if_match FILE DESC MARKER 'SED_EXPRESSION'
#   apply_python_patch FILE DESC MARKER 'PYTHON_CODE'
#   ker_ge  MAJOR MINOR   -> true if current kernel >= MAJOR.MINOR
#
# MARKER = unique fragment of OLD code - patch is skipped if marker not found (idempotent)
# SRC, DRY_RUN, pi, warn - available from main script
#
# VERSIONING POLICY:
#   Script requires kernel 7.0+. All known patches are unconditional
#   (always applied), because the TBS repo does not track mainline kernel API changes.
#   Idempotency (marker check) ensures patches won't corrupt code if TBS
#   ever fixes their sources upstream.
#
#   When a new error appears specific to a particular version (e.g. 7.3+),
#   wrap it in: if ker_ge 7 3; then ... fi

# ---------------------------------------------------------------------------
# TBS_PERF bookkeeping
#
# Perf patches modify the TBS tree in place. Before the first perf run each
# file is copied to <file>.perf-orig; running again WITHOUT TBS_PERF=1
# restores those baselines, so `git pull` stays clean afterwards.
# ---------------------------------------------------------------------------
PERF_FILES=(
    "$SRC/drivers/media/dvb-frontends/si2183.c"
    "$SRC/drivers/media/dvb-frontends/gx1133.c"
    "$SRC/drivers/media/dvb-frontends/cx24117.c"
    "$SRC/drivers/media/dvb-frontends/tas2101.c"
    "$SRC/drivers/media/dvb-frontends/si2168.c"
    "$SRC/drivers/media/dvb-frontends/m88rs6060.c"
    "$SRC/drivers/media/dvb-frontends/avl6882.c"
    "$SRC/drivers/media/dvb-frontends/stv091x.c"
    "$SRC/drivers/media/tuners/av201x.c"
    "$SRC/drivers/media/tuners/stv6120.c"
)

perf_backup() {
    local f
    [[ "$DRY_RUN" -eq 1 ]] && { pi "[DRY-RUN] save *.perf-orig baselines"; return 0; }
    for f in "${PERF_FILES[@]}"; do
        [[ -f "$f" ]] || continue
        [[ -f "${f}.perf-orig" ]] && continue
        cp -p "$f" "${f}.perf-orig" || warn "  Cannot back up: $f"
    done
    info "Perf baselines saved (*.perf-orig) - rerun without TBS_PERF=1 to revert"
}

perf_restore() {
    local bak src
    [[ "$DRY_RUN" -eq 1 ]] && { pi "[DRY-RUN] restore *.perf-orig baselines"; return 0; }
    while IFS= read -r -d '' bak; do
        src="${bak%.perf-orig}"
        if mv -f "$bak" "$src"; then
            info "  Reverted perf patch: ${src#"$SRC"/}"
        else
            warn "  Cannot revert: $src"
        fi
    done < <(find "$SRC/drivers/media" -type f -name '*.perf-orig' -print0 2>/dev/null)
}

# ---------------------------------------------------------------------------
# TBS-specific additions to the DISTRO kernel headers.
#
# We do not copy TBS's whole headers (they are an old kernel snapshot). We
# take the distro header as the base and insert only what TBS needs and what
# does not exist in any kernel: frontend callbacks, modcode, TBS enums,
# structs and ioctls. The files are backed up (*.orig) and restored on EXIT.
# ---------------------------------------------------------------------------
apply_tbs_header_additions() {
    local py_common py_uapi

    [[ -f "$H1" ]] || { error "Kernel header not found: $H1"; return 1; }
    [[ -f "$H2" ]] || { error "Kernel uapi header not found: $H2"; return 1; }

    backup_header "$H1"
    backup_header "$H2"

    py_common='
import re, sys
f = sys.argv[1]
t = open(f).read()
changed = False

if "int (*set_property)(struct dvb_frontend" not in t:
    anchor = "\tstruct analog_demod_ops analog_ops;\n"
    if anchor not in t:
        print("  anchor analog_ops not found"); sys.exit(2)
    block = """\tint (*set_property)(struct dvb_frontend *fe, u32 cmd, u32 data);

\tvoid (*spi_read)(struct dvb_frontend *fe, struct ecp3_info *ecp3inf);
\tvoid (*spi_write)(struct dvb_frontend *fe, struct ecp3_info *ecp3inf);

\tvoid (*mcu_read)(struct dvb_frontend *fe, struct mcu24cxx_info *mcu24cxxinf);
\tvoid (*mcu_write)(struct dvb_frontend *fe, struct mcu24cxx_info *mcu24cxxinf);

\tvoid (*reg_i2cread)(struct dvb_frontend *fe, struct usbi2c_access *pi2cinf);
\tvoid (*reg_i2cwrite)(struct dvb_frontend *fe, struct usbi2c_access *pi2cinf);

\tvoid (*eeprom_read)(struct dvb_frontend *fe, struct eeprom_info *peepinf);
\tvoid (*eeprom_write)(struct dvb_frontend *fe, struct eeprom_info *peepinf);

\tint (*read_temp)(struct dvb_frontend *fe, s16 *temp);
"""
    t = t.replace(anchor, anchor + block, 1)
    changed = True

if not re.search(r"\bu32\s+modcode\s*;", t):
    m = re.search(r"(u32\s+stream_id\s*;\n)", t)
    if not m:
        print("  anchor stream_id not found"); sys.exit(2)
    t = t[:m.end(1)] + "\tu32\t\t\tmodcode;\n" + t[m.end(1):]
    changed = True

if changed:
    open(f, "w").write(t)
    print("  OK: TBS callbacks/modcode inserted")
else:
    print("  already applied")'

    py_uapi='
import re, sys
f = sys.argv[1]
t = open(f).read()
changed = False

if "FEC_29_45" not in t:
    anchor = "\tFEC_7_15,\n"
    if anchor not in t:
        print("  anchor FEC_7_15 not found"); sys.exit(2)
    t = t.replace(anchor, anchor + "\tFEC_29_45,\n\tFEC_31_45,\n\tFEC_R_58,\n\tFEC_R_60,\n\tFEC_R_62,\n\tFEC_R_5E,\n", 1)
    changed = True

if "QAM_512" not in t:
    anchor = "\tAPSK_64_L,\n"
    if anchor not in t:
        print("  anchor APSK_64_L not found"); sys.exit(2)
    t = t.replace(anchor, anchor + "\tQAM_512,\n\tAPSK_128,\n\tAPSK_256,\n\tAPSK_128_L,\n\tAPSK_256_L,\n\tAPSK_1024,\n", 1)
    changed = True

if "DTV_MODCODE" not in t:
    old = "#define DTV_DVBT2_PLP_ID_LEGACY\t43\n"
    new = ("#define DTV_DVBT2_PLP_ID_LEGACY\tDTV_STREAM_ID\n"
           "#define DTV_MODCODE\t\t43\n"
           "#define LNA_AUTO\t\t(~0U)\n"
           "#define MODCODE_ALL\t\t(~0U)\n")
    if old in t:
        t = t.replace(old, new, 1)
    else:
        t2 = re.sub(r"#define DTV_DVBT2_PLP_ID_LEGACY\s+43\n", new, t, count=1)
        if t2 == t:
            print("  anchor DTV_DVBT2_PLP_ID_LEGACY not found"); sys.exit(2)
        t = t2
    changed = True

if "struct ecp3_info" not in t:
    idx = t.rfind("#endif")
    if idx < 0:
        print("  final #endif not found"); sys.exit(2)
    block = """struct ecp3_info {
\t__u8 reg;
\t__u32 data;
};

struct mcu24cxx_info {
\t__u32 bassaddr;
\t__u8 reg;
\t__u32 data;
};

struct mcu24cxx32_info {
\t__u32 bassaddr;
\t__u32 reg;
\t__u32 data;
};

struct usbi2c_access {
\t__u8 chip_addr;
\t__u8 reg;
\t__u8 num;
\t__u8 buf[8];
};

struct eeprom_info {
\t__u8 reg;
\t__u8 data;
};

#define FE_ECP3FW_READ\t\t_IOR('"'"'o'"'"', 90, struct ecp3_info)
#define FE_ECP3FW_WRITE\t\t_IOW('"'"'o'"'"', 91, struct ecp3_info)
#define FE_24CXX_READ\t\t_IOR('"'"'o'"'"', 92, struct mcu24cxx_info)
#define FE_24CXX_WRITE\t\t_IOW('"'"'o'"'"', 93, struct mcu24cxx_info)
#define FE_REGI2C_READ\t\t_IOR('"'"'o'"'"', 94, struct usbi2c_access)
#define FE_REGI2C_WRITE\t\t_IOW('"'"'o'"'"', 95, struct usbi2c_access)
#define FE_EEPROM_READ\t\t_IOR('"'"'o'"'"', 96, struct eeprom_info)
#define FE_EEPROM_WRITE\t\t_IOW('"'"'o'"'"', 97, struct eeprom_info)
#define FE_READ_TEMP\t\t_IOR('"'"'o'"'"', 98, __s16)

"""
    t = t[:idx] + block + t[idx:]
    changed = True

if changed:
    open(f, "w").write(t)
    print("  OK: TBS enums/structs/ioctls inserted")
else:
    print("  already applied")'

    apply_python_patch "$H1" "dvb_frontend.h: TBS callbacks + modcode" \
        "struct dvb_frontend_ops" "$py_common"
    apply_python_patch "$H2" "frontend.h: TBS enums/structs/ioctls" \
        "enum fe_caps" "$py_uapi"

    [[ "$DRY_RUN" -eq 1 ]] && return 0

    # Post-conditions: a missing addition would otherwise show up as a
    # confusing compile error much later.
    grep -q 'int (\*set_property)(struct dvb_frontend' "$H1" || \
        error "TBS header addition failed: set_property missing in $H1"
    grep -q 'modcode;' "$H1" || \
        error "TBS header addition failed: modcode missing in $H1"
    grep -q 'DTV_MODCODE' "$H2" || \
        error "TBS header addition failed: DTV_MODCODE missing in $H2"
    grep -q 'struct ecp3_info' "$H2" || \
        error "TBS header addition failed: ecp3_info missing in $H2"
    info "TBS header additions OK."
}

apply_kernel_api_patches() {
    step "Applying kernel API patches (${KVER})"

    # -----------------------------------------------------------------------
    # dvb-core/dmxdev.c
    #
    # TBS repo does not sync dmxdev.c with mainline. All patches below address
    # API changes introduced in kernel 6.19+ and still required on 7.x.
    # Applied unconditionally (marker check handles idempotency).
    # -----------------------------------------------------------------------
    pi "dmxdev.c: API patches..."

    # from_timer() -> timer_container_of()
    # Kernel 6.19: from_timer() removed, replaced by timer_container_of().
    apply_sed_if_match \
        "$SRC/drivers/media/dvb-core/dmxdev.c" \
        "dmxdev: from_timer -> timer_container_of" \
        "from_timer(dmxdevfilter" \
        's/from_timer(\(dmxdevfilter\), t, timer)/timer_container_of(dmxdevfilter, t, timer)/g'

    # del_timer() -> timer_delete()
    # Kernel 6.19: del_timer() replaced by timer_delete().
    apply_sed_if_match \
        "$SRC/drivers/media/dvb-core/dmxdev.c" \
        "dmxdev: del_timer -> timer_delete" \
        "del_timer(" \
        's/del_timer(/timer_delete(/g'

    # dvb_vb2_fill_buffer: 4 args -> 5 (added flush=NULL)
    # Kernel 6.19: dvb_vb2_fill_buffer macro extended with flush argument.
    apply_python_patch \
        "$SRC/drivers/media/dvb-core/dmxdev.c" \
        "dmxdev: dvb_vb2_fill_buffer +flush=NULL" \
        "dvb_vb2_fill_buffer" \
        'import sys, re
f = sys.argv[1]; txt = open(f).read()
pat = re.compile(r"dvb_vb2_fill_buffer(\([^)]+?),(\s*buffer_flags\s*)\)", re.DOTALL)
def add_null(m):
    s = m.group(0); return s[:s.rfind(")")] + ", NULL)"
new = pat.sub(add_null, txt)
if new != txt:
    open(f,"w").write(new); print("  OK: added flush=NULL")
else:
    print("  No calls to patch")'

    # dvb_vb2_init: 3 args -> 4 (added mutex)
    # Kernel 7.0: dvb_vb2_init() extended with struct mutex *mutex as 3rd argument.
    #   Old signature: dvb_vb2_init(ctx, name, non_blocking)
    #   New signature: dvb_vb2_init(ctx, name, mutex, non_blocking)
    # Call 1: dvb_dvr_open    -> &dmxdev->dvr_vb2_ctx,  mutex = &dmxdev->mutex
    # Call 2: dvb_demux_open  -> &dmxdevfilter->vb2_ctx, mutex = &dmxdev->mutex
    apply_python_patch \
        "$SRC/drivers/media/dvb-core/dmxdev.c" \
        "dmxdev: dvb_vb2_init +mutex (dvr_vb2_ctx)" \
        "dvb_vb2_init(&dmxdev->dvr_vb2_ctx" \
        'import sys, re
f = sys.argv[1]; txt = open(f).read()
pat = re.compile(
    r"(dvb_vb2_init\(&dmxdev->dvr_vb2_ctx,\s*\"dvr\",)\s*(file->f_flags\s*&\s*O_NONBLOCK\s*\))",
    re.DOTALL)
new = pat.sub(r"\1\n\t\t\t\t\t     &dmxdev->mutex, \2", txt)
if new != txt:
    open(f,"w").write(new); print("  OK: added &dmxdev->mutex (dvr)")
else:
    print("  No changes needed (already patched?)")'

    apply_python_patch \
        "$SRC/drivers/media/dvb-core/dmxdev.c" \
        "dmxdev: dvb_vb2_init +mutex (demux_filter)" \
        "dvb_vb2_init(&dmxdevfilter->vb2_ctx" \
        'import sys, re
f = sys.argv[1]; txt = open(f).read()
pat = re.compile(
    r"(dvb_vb2_init\(&dmxdevfilter->vb2_ctx,\s*\"demux_filter\",)\s*(file->f_flags\s*&\s*O_NONBLOCK\s*\))",
    re.DOTALL)
new = pat.sub(r"\1\n\t\t     &dmxdev->mutex, \2", txt)
if new != txt:
    open(f,"w").write(new); print("  OK: added &dmxdev->mutex (demux_filter)")
else:
    print("  No changes needed (already patched?)")'

    # -----------------------------------------------------------------------
    # dvb-core/dvb_frontend.c - upstream safety fixes worth carrying even
    # though the TBS core is based on 6.5. These are small, local changes.
    # -----------------------------------------------------------------------
    apply_python_patch \
        "$SRC/drivers/media/dvb-core/dvb_frontend.c" \
        "dvb_frontend: memdup_user -> memdup_array_user" \
        "memdup_user(" \
        'import sys
f = sys.argv[1]; t = open(f).read()
a = "memdup_user(compat_ptr(tvps->props), tvps->num * sizeof(*tvp))"
b = "memdup_array_user(compat_ptr(tvps->props), tvps->num, sizeof(*tvp))"
c = "memdup_user((void __user *)tvps->props, tvps->num * sizeof(*tvp))"
d = "memdup_array_user((void __user *)tvps->props, tvps->num, sizeof(*tvp))"
n = t.count(a) + t.count(c)
t = t.replace(a, b).replace(c, d)
if n:
    open(f, "w").write(t); print("  OK: replaced %d calls" % n)
else:
    print("  already applied")'

    apply_python_patch \
        "$SRC/drivers/media/dvb-core/dvb_frontend.c" \
        "dvb_frontend: FE_READ_* -> -EAGAIN when no thread" \
        "FE_READ_BER" \
        'import sys
f = sys.argv[1]; t = open(f).read(); n = 0
for op in ("read_ber", "read_signal_strength", "read_snr", "read_ucblocks"):
    old = "\t\t\t\terr = fe->ops.%s(fe, parg);\n" % op
    new = ("\t\t\t\tif (fepriv->thread)\n"
           "\t\t\t\t\terr = fe->ops.%s(fe, parg);\n"
           "\t\t\t\telse\n"
           "\t\t\t\t\terr = -EAGAIN;\n") % op
    if old in t:
        t = t.replace(old, new, 1); n += 1
if n:
    open(f, "w").write(t); print("  OK: guarded %d read ops" % n)
else:
    print("  already applied")'

    # -----------------------------------------------------------------------
    # dvb-core/dvb_vb2.c
    #
    # Only compiled when CONFIG_DVB_MMAP=y. TBS's copy predates the 7.x
    # vb2_queue/vb2_core API changes, so adapt it only when the distro enables
    # DVB_MMAP. On the usual Debian/Ubuntu kernels DVB_MMAP is off, the file is
    # not built and this block is skipped.
    # -----------------------------------------------------------------------
    if config_has CONFIG_DVB_MMAP && [[ "$(config_val CONFIG_DVB_MMAP)" == "y" ]]; then
        if grep -q 'min_queued_buffers' "$KSRC/include/media/videobuf2-core.h" 2>/dev/null; then
            pi "dvb_vb2.c: 7.x API patches (CONFIG_DVB_MMAP=y)..."

        apply_python_patch \
            "$SRC/drivers/media/dvb-core/dvb_vb2.c" \
            "dvb_vb2: init mutex + min_queued_buffers" \
            "dvb_vb2_init" \
            'import re, sys
f = sys.argv[1]; t = open(f).read(); changed = False
old_sig = "int dvb_vb2_init(struct dvb_vb2_ctx *ctx, const char *name, int nonblocking)"
new_sig = "int dvb_vb2_init(struct dvb_vb2_ctx *ctx, const char *name,\n\t\t struct mutex *mutex, int nonblocking)"
if old_sig in t:
    t = t.replace(old_sig, new_sig, 1); changed = True
# 7.x uses q->lock (the mutex passed to dvb_vb2_init) instead of the old
# private ctx->mutex + wait_prepare/wait_finish callbacks.
if "_dmxdev_lock" in t:
    t = re.sub(r"static void _dmxdev_lock\(struct vb2_queue \*vq\)\n\{.*?\n\}\n\n", "", t, flags=re.S)
    t = re.sub(r"static void _dmxdev_unlock\(struct vb2_queue \*vq\)\n\{.*?\n\}\n\n", "", t, flags=re.S)
    t = t.replace("\t.wait_prepare\t\t= _dmxdev_unlock,\n", "")
    t = t.replace("\t.wait_finish\t\t= _dmxdev_lock,\n", "")
    changed = True
if "\tmutex_init(&ctx->mutex);\n" in t:
    t = t.replace("\tmutex_init(&ctx->mutex);\n", "", 1); changed = True
if "q->lock = mutex;" not in t:
    a = "\tq->buf_ops = &dvb_vb2_buf_ops;\n"
    if a in t:
        t = t.replace(a, a + "\tq->lock = mutex;\n", 1); changed = True
if "q->min_queued_buffers = 1;" not in t and "\tq->min_buffers_needed = 1;" in t:
    t = t.replace("\tq->min_buffers_needed = 1;", "\tq->min_queued_buffers = 1;", 1); changed = True
if "\tq->num_buffers = 0;\n" in t:
    t = t.replace("\tq->num_buffers = 0;\n", "", 1); changed = True
if changed:
    open(f, "w").write(t); print("  OK: init/mutex/lock")
else:
    print("  already applied")'

        apply_python_patch \
            "$SRC/drivers/media/dvb-core/dvb_vb2.c" \
            "dvb_vb2: fill_buffer +flush" \
            "dvb_vb2_fill_buffer" \
            'import sys
f = sys.argv[1]; t = open(f).read(); changed = False
old = "int dvb_vb2_fill_buffer(struct dvb_vb2_ctx *ctx,\n\t\t\tconst unsigned char *src, int len,\n\t\t\tenum dmx_buffer_flags *buffer_flags)\n{"
new = "int dvb_vb2_fill_buffer(struct dvb_vb2_ctx *ctx,\n\t\t\tconst unsigned char *src, int len,\n\t\t\tenum dmx_buffer_flags *buffer_flags,\n\t\t\tbool flush)\n{"
if old in t:
    t = t.replace(old, new, 1); changed = True
if "if ((flush || ctx->nonblocking) && ctx->buf)" not in t and "if (ctx->nonblocking && ctx->buf)" in t:
    t = t.replace("if (ctx->nonblocking && ctx->buf) {", "if ((flush || ctx->nonblocking) && ctx->buf) {", 1); changed = True
if changed:
    open(f, "w").write(t); print("  OK: fill_buffer +flush")
else:
    print("  already applied")'

        apply_python_patch \
            "$SRC/drivers/media/dvb-core/dvb_vb2.c" \
            "dvb_vb2: vb2_core_* buffer pointers" \
            "vb2_core_querybuf" \
            'import sys
f = sys.argv[1]; t = open(f).read(); changed = False
old_q = ("int dvb_vb2_querybuf(struct dvb_vb2_ctx *ctx, struct dmx_buffer *b)\n"
         "{\n"
         "\tstruct vb2_queue *q = &ctx->vb_q;\n"
         "\n"
         "\tif (b->index >= q->num_buffers) {\n"
         "\t\tdprintk(1, \"[%s] buffer index out of range\\n\", ctx->name);\n"
         "\t\treturn -EINVAL;\n"
         "\t}\n"
         "\tvb2_core_querybuf(&ctx->vb_q, b->index, b);")
new_q = ("int dvb_vb2_querybuf(struct dvb_vb2_ctx *ctx, struct dmx_buffer *b)\n"
         "{\n"
         "\tstruct vb2_queue *q = &ctx->vb_q;\n"
         "\tstruct vb2_buffer *vb2 = vb2_get_buffer(q, b->index);\n"
         "\n"
         "\tif (!vb2) {\n"
         "\t\tdprintk(1, \"[%s] buffer index out of range\\n\", ctx->name);\n"
         "\t\treturn -EINVAL;\n"
         "\t}\n"
         "\tvb2_core_querybuf(&ctx->vb_q, vb2, b);")
if old_q in t:
    t = t.replace(old_q, new_q, 1); changed = True
old_e = ("int dvb_vb2_expbuf(struct dvb_vb2_ctx *ctx, struct dmx_exportbuffer *exp)\n"
         "{\n"
         "\tstruct vb2_queue *q = &ctx->vb_q;\n"
         "\tint ret;\n"
         "\n"
         "\tret = vb2_core_expbuf(&ctx->vb_q, &exp->fd, q->type, exp->index,\n"
         "\t\t\t      0, exp->flags);")
new_e = ("int dvb_vb2_expbuf(struct dvb_vb2_ctx *ctx, struct dmx_exportbuffer *exp)\n"
         "{\n"
         "\tstruct vb2_queue *q = &ctx->vb_q;\n"
         "\tstruct vb2_buffer *vb2 = vb2_get_buffer(q, exp->index);\n"
         "\tint ret;\n"
         "\n"
         "\tif (!vb2) {\n"
         "\t\tdprintk(1, \"[%s] buffer index out of range\\n\", ctx->name);\n"
         "\t\treturn -EINVAL;\n"
         "\t}\n"
         "\tret = vb2_core_expbuf(&ctx->vb_q, &exp->fd, q->type, vb2,\n"
         "\t\t\t      0, exp->flags);")
if old_e in t:
    t = t.replace(old_e, new_e, 1); changed = True
old_b = ("int dvb_vb2_qbuf(struct dvb_vb2_ctx *ctx, struct dmx_buffer *b)\n"
         "{\n"
         "\tstruct vb2_queue *q = &ctx->vb_q;\n"
         "\tint ret;\n"
         "\n"
         "\tif (b->index >= q->num_buffers) {\n"
         "\t\tdprintk(1, \"[%s] buffer index out of range\\n\", ctx->name);\n"
         "\t\treturn -EINVAL;\n"
         "\t}\n"
         "\tret = vb2_core_qbuf(&ctx->vb_q, b->index, b, NULL);")
new_b = ("int dvb_vb2_qbuf(struct dvb_vb2_ctx *ctx, struct dmx_buffer *b)\n"
         "{\n"
         "\tstruct vb2_queue *q = &ctx->vb_q;\n"
         "\tstruct vb2_buffer *vb2 = vb2_get_buffer(q, b->index);\n"
         "\tint ret;\n"
         "\n"
         "\tif (!vb2) {\n"
         "\t\tdprintk(1, \"[%s] buffer index out of range\\n\", ctx->name);\n"
         "\t\treturn -EINVAL;\n"
         "\t}\n"
         "\tret = vb2_core_qbuf(&ctx->vb_q, vb2, b, NULL);")
if old_b in t:
    t = t.replace(old_b, new_b, 1); changed = True
if changed:
    open(f, "w").write(t); print("  OK: vb2_core buffer pointers")
else:
    print("  already applied")'

        local dvb_vb2="$SRC/drivers/media/dvb-core/dvb_vb2.c"
        grep -q 'bool flush' "$dvb_vb2" || \
            warn "dvb_vb2.c: fill_buffer patch did not apply (API drift?)"
        grep -q 'q->lock = mutex;' "$dvb_vb2" || \
            warn "dvb_vb2.c: init mutex patch did not apply (API drift?)"
        grep -q 'vb2_get_buffer(q, b->index)' "$dvb_vb2" || \
            warn "dvb_vb2.c: querybuf patch did not apply (API drift?)"
        else
            info "Older vb2 API detected - skipping dvb_vb2.c 7.x patches"
        fi
    else
        info "CONFIG_DVB_MMAP is not enabled - skipping dvb_vb2.c patches"
    fi

    # -----------------------------------------------------------------------
    # dvb-frontends/dvb-pll.c
    #
    # ida_simple_get/ida_simple_remove -> ida_alloc_max/ida_free
    # Kernel 6.19: old IDA simple API removed. dvb-pll.c is NOT part of the
    # minimal build, so this is opt-in: unavailable IDs could otherwise be
    # corrupted in an offline snapshot by repeated patching.
    # Enable with TBS_PATCH_DVB_PLL=1 if you add dvb-pll to the build.
    # -----------------------------------------------------------------------
    if [[ "${TBS_PATCH_DVB_PLL:-0}" == "1" ]]; then
        apply_sed_if_match \
            "$SRC/drivers/media/dvb-frontends/dvb-pll.c" \
            "dvb-pll: ida_simple_get/remove -> ida_alloc_max/ida_free" \
            "ida_simple_get(&pll_ida" \
            's/ida_simple_get(&pll_ida, 0, DVB_PLL_MAX, GFP_KERNEL)/ida_alloc_max(\&pll_ida, DVB_PLL_MAX - 1, GFP_KERNEL)/g'

        apply_sed_if_match \
            "$SRC/drivers/media/dvb-frontends/dvb-pll.c" \
            "dvb-pll: ida_simple_remove -> ida_free" \
            "ida_simple_remove(&pll_ida" \
            's|ida_simple_remove(&pll_ida, \([^)]*\))|ida_free(\&pll_ida, \1)|g'
    fi

    # -----------------------------------------------------------------------
    # dvb-frontends/avl6882.h
    #
    # IS_REACHABLE(CONFIG_DVB_AVL6882) block -> unconditional extern.
    # When compiling out-of-tree, IS_REACHABLE expands to 0, hiding the
    # attach prototype and causing a linker error.
    # -----------------------------------------------------------------------
    apply_python_patch \
        "$SRC/drivers/media/dvb-frontends/avl6882.h" \
        "avl6882.h: IS_REACHABLE -> unconditional extern" \
        "IS_REACHABLE(CONFIG_DVB_AVL6882)" \
        'import sys, re
f = sys.argv[1]; txt = open(f).read()
pat = re.compile(
    r"#if\s+IS_REACHABLE\(CONFIG_DVB_AVL6882\).*?"
    r"(extern\s+struct\s+dvb_frontend\s*\*\s*avl6882_attach[^;]+;)"
    r".*?#endif[^\n]*CONFIG_DVB_AVL6882[^\n]*", re.DOTALL)
new = pat.sub(r"\1", txt)
if new != txt:
    open(f,"w").write(new); print("  OK: replaced IS_REACHABLE block")
else:
    print("  IS_REACHABLE block not found (already patched?)")'

    # -----------------------------------------------------------------------
    # dvb-frontends/cxd2820r_core.c
    #
    # gpio_chip.set: signature change void -> int
    # Kernel 6.19: .set callback in struct gpio_chip changed return type
    # from void to int. TBS has old void declaration causing type mismatch.
    # -----------------------------------------------------------------------
    apply_python_patch \
        "$SRC/drivers/media/dvb-frontends/cxd2820r_core.c" \
        "cxd2820r: gpio_chip.set void -> int" \
        "static void cxd2820r_gpio_set" \
        'import sys
f = sys.argv[1]; txt = open(f).read()
new = txt.replace(
    "static void cxd2820r_gpio_set(struct gpio_chip *chip, unsigned nr, int val)",
    "static int cxd2820r_gpio_set(struct gpio_chip *chip, unsigned nr, int val)"
)
if new != txt:
    open(f,"w").write(new); print("  OK: gpio_set void -> int")
else:
    print("  No changes needed")'

    # After void -> int change, function must return 0 instead of bare return.
    apply_sed_if_match \
        "$SRC/drivers/media/dvb-frontends/cxd2820r_core.c" \
        "cxd2820r: gpio_set return; -> return 0;" \
        "static int cxd2820r_gpio_set" \
        '/static int cxd2820r_gpio_set/,/^}/ s/^\(\s*\)return;$/\1return 0;/'

    # -----------------------------------------------------------------------
    # dvb-frontends/mxl58x.c
    #
    # Unused static functions -> __maybe_unused.
    # TBS code bug (not a kernel API change) - affects all kernels.
    # -----------------------------------------------------------------------
    pi "mxl58x: __maybe_unused for unused static functions..."

    apply_sed_if_match \
        "$SRC/drivers/media/dvb-frontends/mxl58x.c" \
        "mxl58x: write_register_block __maybe_unused" \
        "static int write_register_block(" \
        's/static int write_register_block(/static int __maybe_unused write_register_block(/g'

    apply_sed_if_match \
        "$SRC/drivers/media/dvb-frontends/mxl58x.c" \
        "mxl58x: extract_from_mnemonic __maybe_unused" \
        "static void extract_from_mnemonic(" \
        's/static void extract_from_mnemonic(/static void __maybe_unused extract_from_mnemonic(/g'

    apply_sed_if_match \
        "$SRC/drivers/media/dvb-frontends/mxl58x.c" \
        "mxl58x: CfgDemodAbortTune __maybe_unused" \
        "static int CfgDemodAbortTune(" \
        's/static int CfgDemodAbortTune(/static int __maybe_unused CfgDemodAbortTune(/g'

    # =========================================================================
    # PERFORMANCE PATCHES - disabled by default.
    # Enable with:  TBS_PERF=1 sudo bash install_tbsdtv-smart
    # These modify timing/sleeps only (no data-path or register changes),
    # but they are NOT upstream-tested - A/B on your hardware before keeping.
    # Revert: run again WITHOUT TBS_PERF=1 - the *.perf-orig baselines are
    # restored automatically before the next git pull.
    # =========================================================================
    if [[ "${TBS_PERF:-0}" != "1" ]]; then
        perf_restore
        info "Performance patches disabled (set TBS_PERF=1 to enable)"
    else
    warn "TBS_PERF=1: applying experimental performance patches"
    perf_backup

    # -----------------------------------------------------------------------
    # dvb-frontends/si2183.c - performance tuning (TBS-only driver)
    #
    # 1) si2183_get_tune_settings(): blind settle delay 900 ms -> 300 ms.
    #    The Si2183 firmware reports lock quickly; 900 ms per zap is pure
    #    user-visible latency. A/B test on target hardware; revert this
    #    patch if lock instability appears.
    # 2) si2183_tune(): status poll interval HZ/5 (200 ms) -> HZ/10 (100 ms)
    #    while searching for lock. Faster lock detection; slightly more I2C
    #    traffic (fine with 2-3 tuners).
    # -----------------------------------------------------------------------
    pi "si2183.c: performance patches..."

    apply_sed_if_match \
        "$SRC/drivers/media/dvb-frontends/si2183.c" \
        "si2183: min_delay_ms 900 -> 300" \
        "min_delay_ms = 900" \
        's/min_delay_ms = 900/min_delay_ms = 300/'

    apply_sed_if_match \
        "$SRC/drivers/media/dvb-frontends/si2183.c" \
        "si2183: lock poll HZ/5 -> HZ/10" \
        "*delay = HZ / 5;" \
        's/\*delay = HZ \/ 5;/\*delay = HZ \/ 10;/'

    # -----------------------------------------------------------------------
    # Performance patch set v2 - targeted at the user's cards:
    #   gx1133  = demod in TBS 6902 (TBSECP3)
    #   cx24117 = demod in Technotrend S2-4100 / TBS6922 (SAA716x)
    # All patches reduce blind waits / poll granularity. Idempotent.
    # -----------------------------------------------------------------------
    pi "gx1133.c / cx24117.c: performance patches v2..."

    # gx1133: ADC/core reset settle time in initfe 10ms -> 3ms (4x).
    apply_python_patch \
        "$SRC/drivers/media/dvb-frontends/gx1133.c" \
        "gx1133: initfe reset settle 10ms -> 3ms" \
        "static int gx1133_initfe" \
        'import sys
f = sys.argv[1]; txt = open(f).read()
a = txt.find("static int gx1133_initfe")
b = txt.find("static int gx1133_sleep")
if a < 0 or b < 0 or b < a:
    print("  anchors not found"); sys.exit(0)
seg = txt[a:b]
if "msleep(10);" not in seg:
    print("  already applied"); sys.exit(0)
open(f, "w").write(txt[:a] + seg.replace("msleep(10);", "msleep(3);") + txt[b:])
print("  OK: initfe resets 10ms -> 3ms")'

    # gx1133: tuner PLL settle after set_params 50ms -> 10ms (AV201x locks in ~1-2ms).
    apply_sed_if_match \
        "$SRC/drivers/media/dvb-frontends/gx1133.c" \
        "gx1133: tuner settle 50ms -> 10ms" \
        "msleep(50);" \
        's/msleep(50);/msleep(10);/'

    # gx1133: lock poll 20ms x 15 -> 10ms x 30 (same 300ms worst case, finer detection).
    apply_python_patch \
        "$SRC/drivers/media/dvb-frontends/gx1133.c" \
        "gx1133: lock poll 20ms/15 -> 10ms/30" \
        "i<15; i++" \
        'import sys
f = sys.argv[1]; txt = open(f).read()
old1 = "for (i = 0; i<15; i++) {"
old2 = "msleep(20);\n\t}\n\treturn -EINVAL;"
if old1 not in txt or old2 not in txt:
    print("  anchors not found"); sys.exit(0)
txt = txt.replace(old1, "for (i = 0; i<30; i++) {", 1)
txt = txt.replace(old2, "msleep(10);\n\t}\n\treturn -EINVAL;", 1)
open(f, "w").write(txt)
print("  OK: lock poll 20ms/15 -> 10ms/30")'

    # cx24117: firmware-command busy-wait granularity 20ms -> ~1ms.
    # Every CMD_* pays one dead poll tick (~10-19ms); a zap issues 4-6 commands.
    apply_python_patch \
        "$SRC/drivers/media/dvb-frontends/cx24117.c" \
        "cx24117: EXECUTE poll 20ms -> ~1ms" \
        "CX24117_REG_EXECUTE" \
        'import sys
f = sys.argv[1]; txt = open(f).read()
old = "while (cx24117_readreg(state, CX24117_REG_EXECUTE)) {\n\t\tmsleep(20);"
new = "while (cx24117_readreg(state, CX24117_REG_EXECUTE)) {\n\t\tusleep_range(900, 1100);"
if old not in txt:
    print("  anchor not found"); sys.exit(0)
open(f, "w").write(txt.replace(old, new, 1))
print("  OK: EXECUTE poll 20ms -> ~1ms")'

    # cx24117: lock wait loop 20ms x 50 -> 10ms x 100 (same 1s worst case for
    # the DVB-S2 ROLLOFF_AUTO retry chain, finer lock detection).
    apply_python_patch \
        "$SRC/drivers/media/dvb-frontends/cx24117.c" \
        "cx24117: lock wait 20ms/50 -> 10ms/100" \
        "for (i = 0; i < 50; i++)" \
        'import sys
f = sys.argv[1]; txt = open(f).read()
old1 = "for (i = 0; i < 50; i++) {"
old2 = "\t\t\tmsleep(20);\n\t\t}"
if old1 not in txt or old2 not in txt:
    print("  anchors not found"); sys.exit(0)
txt = txt.replace(old1, "for (i = 0; i < 100; i++) {", 1)
txt = txt.replace(old2, "\t\t\tmsleep(10);\n\t\t}", 1)
open(f, "w").write(txt)
print("  OK: lock wait 20ms/50 -> 10ms/100")'

    # gx1133 + cx24117: status poll interval while searching 200ms -> 100ms.
    apply_sed_if_match \
        "$SRC/drivers/media/dvb-frontends/gx1133.c" \
        "gx1133: tune poll HZ/5 -> HZ/10" \
        "*delay = HZ / 5;" \
        's|\*delay = HZ / 5;|\*delay = HZ / 10;|'
    apply_sed_if_match \
        "$SRC/drivers/media/dvb-frontends/cx24117.c" \
        "cx24117: tune poll HZ/5 -> HZ/10" \
        "*delay = HZ / 5;" \
        's|\*delay = HZ / 5;|\*delay = HZ / 10;|'

    # -----------------------------------------------------------------------
    # Performance patch set v3 - full-tree audit (all built frontends/tuners).
    # Applied files verified against tbsdtv/linux_media@latest.
    # Skipped (measurement windows / spec): stv0900, mb86a16, stb0899,
    #   cx24117 set_voltage, diseqc paths, firmware downloads.
    # -----------------------------------------------------------------------
    pi "v3: av201x/tas2101/si2168/stv6120/m88rs6060/avl6882/stv091x..."

    # av201x (tuner in many cards; 2x msleep(20) per retune -> msleep(5);
    # AV201x PLL locks in ~1-2 ms)
    apply_python_patch \
        "$SRC/drivers/media/tuners/av201x.c" \
        "av201x: retune settle 20ms -> 5ms (x2)" \
        "REG_TUNER_CTRL" \
        'import sys
f = sys.argv[1]; txt = open(f).read()
old1 = "msleep(20);\n\n\t/* set bandwidth */"
old2 = "ret |= av201x_wr(priv, REG_TUNER_CTRL, 0x96);\n\tmsleep(20);"
n = 0
if old1 in txt:
    txt = txt.replace(old1, "msleep(5);\n\n\t/* set bandwidth */", 1); n += 1
if old2 in txt:
    txt = txt.replace(old2, "ret |= av201x_wr(priv, REG_TUNER_CTRL, 0x96);\n\tmsleep(5);", 1); n += 1
if n == 0:
    print("  anchors not found"); sys.exit(0)
open(f, "w").write(txt)
print("  OK: av201x settles patched:", n)'

    # tas2101: lock poll granularity 20ms x 15 -> 10ms x 30 (same 300ms bound)
    apply_python_patch \
        "$SRC/drivers/media/dvb-frontends/tas2101.c" \
        "tas2101: lock poll 20ms/15 -> 10ms/30" \
        "for (i = 0; i<15; i++)" \
        'import sys
f = sys.argv[1]; txt = open(f).read()
hdr = "for (i = 0; i<15; i++) {"
i = txt.find(hdr)
if i < 0:
    print("  anchor not found"); sys.exit(0)
seg = txt[i:i+700]
if "msleep(20);" not in seg:
    print("  loop body anchor not found"); sys.exit(0)
seg = seg.replace("i<15", "i<30", 1).replace("msleep(20);", "msleep(10);", 1)
open(f, "w").write(txt[:i] + seg + txt[i+700:])
print("  OK: tas2101 poll 10ms/30")'

    apply_sed_if_match \
        "$SRC/drivers/media/dvb-frontends/tas2101.c" \
        "tas2101: tune poll HZ/5 -> HZ/10" \
        "*delay = HZ / 5;" \
        's|\*delay = HZ / 5;|\*delay = HZ / 10;|'

    # si2168: blind settle 900ms -> 300ms (same as si2183)
    apply_sed_if_match \
        "$SRC/drivers/media/dvb-frontends/si2168.c" \
        "si2168: min_delay_ms 900 -> 300" \
        "min_delay_ms = 900" \
        's/min_delay_ms = 900/min_delay_ms = 300/'

    # stv6120: redundant VCO-cal settle 10-12ms -> 2-3ms (cal-done already
    # awaited in wait_for_call_done)
    apply_python_patch \
        "$SRC/drivers/media/tuners/stv6120.c" \
        "stv6120: VCO settle 10ms -> 2ms" \
        "usleep_range(10000,12000);" \
        'import sys
f = sys.argv[1]; txt = open(f).read()
old = "usleep_range(10000,12000);"
if old not in txt:
    print("  anchor not found"); sys.exit(0)
open(f, "w").write(txt.replace(old, "usleep_range(2000,3000);", 1))
print("  OK: stv6120 VCO settle 2-3ms")'

    # m88rs6060: internal lock wait 20ms x 150 (3s blind) -> 10ms x 300
    apply_python_patch \
        "$SRC/drivers/media/dvb-frontends/m88rs6060.c" \
        "m88rs6060: lock wait 20ms/150 -> 10ms/300" \
        "for (i = 0; i < 150; i++)" \
        'import sys
f = sys.argv[1]; txt = open(f).read()
hdr = "for (i = 0; i < 150; i++) {"
i = txt.find(hdr)
if i < 0:
    print("  anchor not found"); sys.exit(0)
seg = txt[i:i+400]
if "msleep(20);" not in seg:
    print("  loop body anchor not found"); sys.exit(0)
seg = seg.replace("i < 150", "i < 300", 1).replace("msleep(20);", "msleep(10);", 1)
open(f, "w").write(txt[:i] + seg + txt[i+400:])
print("  OK: m88rs6060 lock wait 10ms/300")'

    # m88rs6060: tune poll HZ/2 (500ms!) -> HZ/10
    apply_sed_if_match \
        "$SRC/drivers/media/dvb-frontends/m88rs6060.c" \
        "m88rs6060: tune poll HZ/2 -> HZ/10" \
        "*delay = HZ / 2;" \
        's|\*delay = HZ / 2;|\*delay = HZ / 10;|'

    # avl6882: tune poll HZ/5 -> HZ/10
    apply_sed_if_match \
        "$SRC/drivers/media/dvb-frontends/avl6882.c" \
        "avl6882: tune poll HZ/5 -> HZ/10" \
        "*delay = HZ / 5;" \
        's|\*delay = HZ / 5;|\*delay = HZ / 10;|'

    # avl6882: firmware-cmd wait granularity 20ms -> 10ms per command
    apply_sed_if_match \
        "$SRC/drivers/media/dvb-frontends/avl6882.c" \
        "avl6882: DEMOD_WAIT_MS 20 -> 10" \
        "define DEMOD_WAIT_MS" \
        's|#define DEMOD_WAIT_MS\t\t(20)|#define DEMOD_WAIT_MS\t\t(10)|'

    # stv091x: tune poll HZ (1s!) -> HZ/10
    apply_sed_if_match \
        "$SRC/drivers/media/dvb-frontends/stv091x.c" \
        "stv091x: tune poll HZ -> HZ/10" \
        "*delay = HZ;" \
        's|\*delay = HZ;|\*delay = HZ / 10;|'

    fi # TBS_PERF

    # -----------------------------------------------------------------------
    # Add new patches above this line.
    # If a patch is specific to a kernel version (e.g. error first appeared in 7.3):
    #   if ker_ge 7 3; then
    #       apply_sed_if_match ...
    #   fi
    # -----------------------------------------------------------------------

    [[ "$DRY_RUN" -eq 1 ]] && info "Dry-run: done." || info "All patches applied."
}