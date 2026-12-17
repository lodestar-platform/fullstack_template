#!/usr/bin/env bash
# secrets-files-lib.sh — source me. Check that the backend and the migration read the app Secret
# as files: each workload of a rendered chart carries the SECRETS_DIR env entry and the mount.
#
#   secrets_files_lib::list_missing   reads the rendered manifests on stdin; prints one line per workload
#                           (backend, migration) that lacks the entry or the mount; empty = all good.

secrets_files_lib::list_missing() {
  awk '
    function flush(   who) {
      who = ""
      if (kind == "Deployment" && comp == "backend") who = "backend"
      else if (kind == "Job" && comp == "migration") who = "migration"
      if (who != "") {
        seen[who] = 1
        if (!env) print who ": no SECRETS_DIR env entry"
        if (!mnt) print who ": no /run/secrets/app mount"
      }
      kind = ""; comp = ""; env = 0; mnt = 0
    }
    /^---$/ { flush(); next }
    /^kind: / { kind = $2 }
    /^ *app.kubernetes.io\/component: / { comp = $2 }
    /^ *- name: SECRETS_DIR$/ { env = 1 }
    /^ *mountPath: \/run\/secrets\/app$/ { mnt = 1 }
    END {
      flush()
      if (!seen["backend"]) print "backend: no Deployment rendered"
      if (!seen["migration"]) print "migration: no Job rendered"
    }'
}
