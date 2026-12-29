;;; guix-channels.scm --- the Guix the config helper runs with when yours
;;; cannot read your configuration.
;;;
;;; lib/guile-config-helper.scm edits config.scm through (guix read-print).
;;; An older Guix (the distribution's Guix 1.4.0 on Ubuntu, for one) either
;;; cannot read G-expressions (#~ ... #$) at all or silently drops the
;;; comments inside them.  When the helper's probe says so, the postinstall
;;; menus and oracle/postinstall/preferences.scm offer to run the helper with
;;; this pinned Guix instead:
;;;
;;;   guix time-machine -C lib/guix-channels.scm -- repl -- \
;;;     lib/guile-config-helper.scm SUBCOMMAND ARGS...
;;;
;;; The offer is currently off (%offer-provided-guix? is #f in both callers):
;;; from the distribution Guix 1.4.0, time-machine cannot build this pin.
;;; The pin stays for a prebuilt provided Guix that will use it.
;;;
;;; This is NOT a system channel file.  Nothing reconfigures with it, nothing
;;; copies it to ~/.config/guix/channels.scm, and your own `guix pull' never
;;; reads it.  It only chooses which Guix runs the helper.
;;;
;;; Moving the pin: change the commit to one on which the helper's tests pass
;;; (lib/tests/test-config-helper-edits.scm, test-config-helper-comments.scm,
;;; postinstall/tests/test-customize.scm and
;;; oracle/tests/test-oracle-preferences.scm, run with that Guix).  It is
;;; deliberately not tied to the known-good/ pins: those record what a
;;; particular machine runs, and they move for different reasons.

(list (channel
       (name 'guix)
       (url "https://git.savannah.gnu.org/git/guix.git")
       (branch "master")
       (commit "df2d121208127ac22f10e0f7c2f38d6c74e106a3")
       (introduction
        (make-channel-introduction
         "9edb3f66fd807b096b48283debdcddccfea34bad"
         (openpgp-fingerprint
          "BBB0 2DDF 2CEA F6A8 0D1D  E643 A2A0 6DF2 A33A 54FA")))))
