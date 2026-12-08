{{/*
   The migration Job's spec body (everything under "spec:"), a named template so that the Job and
   its name (migration.jobName: checksum, chart.migrationJobName) render the very same text. It must
   not reference the Job's name: that would recurse.
*/}}
{{- define "chart.migrationJobSpec" -}}
  backoffLimit: 3
  activeDeadlineSeconds: 300
{{- if not (kindIs "invalid" .Values.migration.ttlSecondsAfterFinished) }}
  ttlSecondsAfterFinished: {{ .Values.migration.ttlSecondsAfterFinished | int64 }}
{{- end }}
  template:
    metadata:
      labels:
{{- include "chart.labels" . | nindent 8 }}
        app.kubernetes.io/component: migration
    spec:
      serviceAccountName: {{ include "chart.serviceAccountName" . }}
      automountServiceAccountToken: {{ .Values.serviceAccount.automountServiceAccountToken }}
      {{- include "chart.imagePullSecrets" . | indent 6 }}
      restartPolicy: Never
      securityContext:
        runAsNonRoot: true
        runAsUser: 10001
        fsGroup: 10001
        seccompProfile:
          type: RuntimeDefault
      initContainers:
        {{- with include "chart.extraInitContainers" . }}
        {{- . | nindent 8 }}
        {{- end }}
        - name: wait-for-db
          image: {{ include "chart.image" (dict "image" .Values.postgresql.clientImage) }}
          command:
            - /bin/sh
            - -c
            - |
              echo "Waiting for PostgreSQL at ${DB_HOST}:${DB_PORT} ..."
              # -U only labels the attempt (pg_isready does not authenticate), but libpq refuses to
              # attempt one without a user, and this UID has no passwd entry.
              DB_USER=$(cat "${DB_USER_FILE}")
              until pg_isready -h "${DB_HOST}" -p "${DB_PORT}" -U "${DB_USER}" -d "${DB_NAME}"; do
                echo "  PostgreSQL not ready, retrying in 2s ..."
                sleep 2
              done
              echo "PostgreSQL is ready."
          env:
            - name: DB_USER_FILE
              value: /run/secrets/db/DB_USER
            {{- include "chart.dbEnv" . | nindent 12 }}
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            - name: db-user
              mountPath: /run/secrets/db
              readOnly: true
          resources:
{{- include "chart.resources" .Values.resources.waitForDb | nindent 12 }}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true   # the only writable path is the /tmp emptyDir
            capabilities:
              drop: ["ALL"]
      containers:
        - name: migrate
          image: {{ include "chart.image" (dict "image" .Values.images.backend) }}
          imagePullPolicy: {{ .Values.imagePullPolicy }}
          # The database host, port and name come from the env below (values, never the app
          # ConfigMap); the user and password are files under SECRETS_DIR, from which the settings
          # build the database URL.
          command:
            - /usr/bin/tini
            - --
            - /app/.venv/bin/python
            - -m
            - your_service_name.backend.db.run_migrations
          env:
            {{- include "chart.dbEnv" . | nindent 12 }}
            {{- include "chart.dbOptionalEnv" . | nindent 12 }}
            - name: SECRETS_DIR
              value: {{ include "chart.appSecretsDir" . }}
            {{- include "chart.dbCaEnv" . | nindent 12 }}
            {{- /* Test-only (tests.migration): only with tests.enabled, which production refuses. */}}
            {{- if .Values.tests.enabled }}
            {{- with .Values.tests.migration }}
            {{- if .delaySeconds }}
            - name: MIGRATION_TEST_DELAY_SECONDS
              value: {{ .delaySeconds | int | quote }}
            {{- end }}
            {{- if .fail }}
            - name: MIGRATION_TEST_FAIL
              value: "true"
            {{- end }}
            {{- end }}
            {{- end }}
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            {{- include "chart.appSecretVolumeMount" . | nindent 12 }}
            {{- include "chart.dbCaVolumeMount" . | nindent 12 }}
          resources:
{{- include "chart.resources" .Values.resources.migration | nindent 12 }}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true   # the only writable path is the /tmp emptyDir
            capabilities:
              drop: ["ALL"]
      volumes:
        - name: tmp
          emptyDir:
            medium: Memory
            sizeLimit: 128Mi
        # The wait step (a third-party client image) gets only the user it names, as a file (read
        # through the Pod's fsGroup); migrate gets the whole app Secret, the settings' source.
        - name: db-user
          secret:
            secretName: {{ include "chart.secretName" . }}
            defaultMode: 0440
            items:
              - {key: DB_USER, path: DB_USER}
        {{- include "chart.appSecretVolume" . | nindent 8 }}
        {{- include "chart.dbCaVolume" . | nindent 8 }}
{{- end -}}
