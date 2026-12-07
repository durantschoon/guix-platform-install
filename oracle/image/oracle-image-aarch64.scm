;;; Guix System image for aarch64: OCI Always Free VM.Standard.A1.Flex, and
;;; the same image booted in UTM on an Apple Silicon Mac (CHECKLIST.md G2.0).
;;;
;;; Build NATIVELY on an aarch64 host (there is no cross path for a whole
;;; system image here; see G2.0 M1 for the builder used):
;;;
;;;   guix system image -t qcow2-gpt --image-size=50G \
;;;        oracle/image/oracle-image-aarch64.scm
;;;
;;; Import into OCI with launch mode NATIVE (UEFI).  PARAVIRTUALIZED is the
;;; x86 image's BIOS mode and does not apply to A1 shapes.
;;;
;;; Everything that is not architecture-specific -- users, sudo, sshd, the
;;; metadata SSH key service, the swap file, the "Guix_image" root label -- is
;;; inherited unchanged from oracle-image.scm, so the two images cannot drift
;;; apart on those.  Only what differs on aarch64 is overridden below; each
;;; override is justified in oracle-image-aarch64_purpose.txt.

(use-modules (gnu))

;; The x86 definition, evaluated as-is.  Its last form is the
;; <operating-system>, which is what `load' returns.  It resolves its own
;; local files (authorized-key.pub, metadata-ssh-keys.scm) relative to its own
;; directory, which is this one.
(define %oracle-x86-os
  (load (string-append (dirname (or (current-filename) "."))
                       "/oracle-image.scm")))

(operating-system
 (inherit %oracle-x86-os)

 ;; ttyAMA0 is the PL011 UART that both QEMU's `virt' machine (UTM) and OCI's
 ;; Ampere A1 shapes expose; ttyS0 does not exist there.  Listing it last makes
 ;; it the primary console, as on x86, so panics reach the OCI serial console.
 ;; console=tty0 keeps output on the virtual display, which UTM shows.
 (kernel-arguments
  (append '("console=tty0" "console=ttyAMA0,115200n8")
          %default-kernel-arguments))

 ;; From Guix's own gnu/system/examples/vm-image-efi.tmpl: on AArch64 the
 ;; boot disk can be SCSI (OCI attaches the boot volume via virtio-scsi), and
 ;; virtio_scsi alone is not enough without the SCSI disk driver.
 (initrd-modules (cons* "sd_mod" "sr_mod" %base-initrd-modules))

 ;; UEFI GRUB, matching the 'qcow2-gpt' image type (GPT + ESP).  No serial
 ;; terminal settings: under UEFI, GRUB's console output goes through the
 ;; firmware, which already mirrors it to the serial line on both targets.
 (bootloader
  (bootloader-configuration
   (bootloader grub-efi-bootloader)
   (targets '("/boot/efi"))
   (terminal-outputs '(console))
   (timeout 3)))

 ;; Root as in the x86 image, plus the ESP, so that a later
 ;; `guix system reconfigure' can install GRUB into it.  "GNU-ESP" is the
 ;; label 'guix system image' gives the ESP (gnu/system/image.scm,
 ;; esp-partition/grub), and Guix's EFI VM template mounts it the same way.
 (file-systems
  (cons* (file-system
          (mount-point "/")
          (device (file-system-label "Guix_image"))
          (type "ext4"))
         (file-system
          (mount-point "/boot/efi")
          (device (file-system-label "GNU-ESP"))
          (type "vfat"))
         %base-file-systems)))
