# mali GPU enablement debugging

## Context

Fair. Here's what we actually know for certain:

1. **The fix is correct** — `reg_vgpu` + `mali-supply` + `power-domains` in the
DTB is exactly what's needed, confirmed by the community.

2. **The DTB being loaded is not the 5.9-hdmisnd one** — `/sys/firmware/fdt` has
no mali node at all.

3. **U-Boot source of DTB is unknown** — it's not loading it from any file
we can find. It's likely compiled into U-Boot or passed by the preloader. The
`bootm $kaddr` with no DTB argument is the tell.

**The one thing that will definitively resolve this: capture U-Boot output from
power-on.** Connect minicom *before* powering the board, not after. You'll see
exactly what U-Boot loads and from where. That's the missing piece.

**Alternatively**, the nuclear option that bypasses all of this: build a uImage
with the DTB appended using `make uImage dtbs` then manually concatenating:

```bash
cat arch/arm/boot/zImage arch/arm/boot/dts/mt7623n-bananapi-bpi-r2.dtb > zImage-dtb
mkimage -A arm -O linux -T kernel -C none -a 0x80008000 -e 0x80008000 \
    -n "Linux 5.9" -d zImage-dtb uImage-with-dtb
```

That way regardless of what DTB U-Boot tries to pass, the kernel uses its own
appended one.

But honestly — get the U-Boot serial output first. Everything else is guessing.

---

## Notes

* how many unknown variables
* how to square-one clean own setup
* trace the path of the dtb

* what are the components, what do they do, what's uboot have control over
  * boot sequence
    * some proprietary arm silicon init
    * uboot as the bootloader
      * what exactly does it have control over? what can it pick? what can it
        override?
      * where is it all specified? is there a uboot .config where every lever
        it can pull is explicitly defined? 
    * kernel, "linux", dtb? uzImage? who chooses what? can they mix however?
      how come i've installed all those different kernels, `uname -r` always
      returned what i expected it to, and yet there's doubts what actually
      booted from where?

* can we purge, build and flash an end-to-end chain eliminating all
  uncertainties? as in we wipe the sd, the emmc, the spi flash(?) where the
  uboot sits, we build it from ground up, from uboot with desired configuration
  up to the kernel, modules and userspace and flash it to have a deterministic
  boot flow and loads?

* how can we trace the path of the dtb? somehow, it resides in the source under
  arch/arm/../mt...dtb, and yet we build it with make, and then take it from
  the same source (as i understand) folder and copy onto the board? so, what's
  the file pre-make, what's the make output, after it's copied on the board
  what are the agents that can load it, how do we verify what has been loaded?
  does the kernel know it? does it have to be ripped from uboot somehow?

---


* [2017-0210-bpi-r2-android6.zip](https://pan.baidu.com/s/1pMrroy3) - likely has working vpu

---

fatload mmc 1:1 0x80200000 bananapi/bpi-r2/linux/uImage_nodt
fatload mmc 1:1 0x83000000 bananapi/bpi-r2/linux/dtb/bpi-r2.dtb
bootm 0x80200000 - 0x83000000
