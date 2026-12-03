#!/bin/bash

# ==========================================================
#              GENERIC BACKUP SCRIPT
# ==========================================================
#
# Usage:
#
#   -d <database_name>    Name of the database to dump.
#                          Omit to skip the database backup entirely.
#   -w <webfiles_path>     Source directory to archive (e.g. private_html,
#                          public_html, or any app's file root).
#                          Omit to skip the web-files backup entirely.
#   -b <db_backup_path>    Destination root for DB dumps.
#                          Required if -d is used.
#   -f <web_backup_path>   Destination root for web-file archives.
#                          Required if -w is used.
#
# Neither flag is mandatory on its own - if -d is omitted, no DB backup is
# attempted (no error); if -w is omitted, no web-files backup is attempted
# (no error). At least one of -d / -w must be given, otherwise there is
# nothing for the script to do.
#
# IMPORTANT: DB and web-files backups are independent of each other. If the
# DB backup fails (wrong DB name, mysqldump error, disk space, etc.) the
# script logs the specific reason, sends a failure alert for that part,
# and CONTINUES on to the web-files backup rather than aborting. The final
# Slack summary reflects whichever parts actually succeeded or failed.
#
# Examples:
#
# Database only:
#   $0 -d database_name -b /path/to/DBbackup
#
# Web files only:
#   $0 -w /path/to/webfiles -f /path/to/backup
#
# Both:
#   $0 -d database_name \
#      -w /path/to/webfiles \
#      -b /path/to/DBbackup \
#      -f /path/to/backup
#
# Optional retention (env vars, only applied if defined):
#
#   DB_RETENTION=7
#   FILE_RETENTION=14
#
# Slack:
#
#   SLACK_WEBHOOK_URL="https://hooks.slack.com/..."
#
# ==========================================================

set -u
set -o pipefail

# Pin PATH explicitly - cron's PATH is minimal and we can't rely on it.
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"


# ==========================================================
#              VARIABLES
# ==========================================================

DB_NAME=""
WEBFILES_PATH=""
DB_BACKUP_PATH=""
WEB_BACKUP_PATH=""

DB_RETENTION="${DB_RETENTION:-}"
FILE_RETENTION="${FILE_RETENTION:-}"

DATE=$(date +%d-%b-%Y)
BACKUP_TIMESTAMP=$(date +%F_%H-%M-%S)

SERVER_IP="$(hostname -I | awk '{print $1}')"
SERVER_NAME="$(hostname)"

# Track partially-written files so a killed/interrupted run doesn't leave
# a corrupt dump/archive behind. Cleared to "" once each file is confirmed
# complete. Both are checked independently since DB and web backups now
# run one after another regardless of whether the earlier one failed.
DB_TMP_TARGET=""
WEB_TMP_TARGET=""

cleanup() {
    if [ -n "$DB_TMP_TARGET" ] && [ -f "$DB_TMP_TARGET" ]; then
        echo "Cleaning up incomplete DB dump: $DB_TMP_TARGET"
        rm -f "$DB_TMP_TARGET"
    fi
    if [ -n "$WEB_TMP_TARGET" ] && [ -f "$WEB_TMP_TARGET" ]; then
        echo "Cleaning up incomplete web archive: $WEB_TMP_TARGET"
        rm -f "$WEB_TMP_TARGET"
    fi
}
trap cleanup EXIT INT TERM


# ==========================================================
#              PARSE ARGUMENTS
# ==========================================================

while getopts ":d:w:b:f:" OPTION
do

    case "$OPTION" in

        d)
            DB_NAME="$OPTARG"
            ;;

        w)
            WEBFILES_PATH="$OPTARG"
            ;;

        b)
            DB_BACKUP_PATH="$OPTARG"
            ;;

        f)
            WEB_BACKUP_PATH="$OPTARG"
            ;;

        :)
            echo "ERROR: Option -$OPTARG requires an argument."
            exit 1
            ;;

        \?)
            echo "ERROR: Invalid option -$OPTARG."
            exit 1
            ;;

    esac

done

if [ -z "$DB_NAME" ] && [ -z "$WEBFILES_PATH" ]; then
    echo "ERROR: Nothing to back up. Provide -d and/or -w."
    exit 1
fi

if [ -n "$DB_NAME" ] && [ -z "$DB_BACKUP_PATH" ]; then
    echo "ERROR: -d was given but -b (DB backup destination) was not."
    exit 1
fi

if [ -n "$WEBFILES_PATH" ] && [ -z "$WEB_BACKUP_PATH" ]; then
    echo "ERROR: -w was given but -f (web backup destination) was not."
    exit 1
fi


# ==========================================================
#              DETECT INFRASTRUCTURE
# ==========================================================

# Second field of "ipinfo.io/org" (e.g. "AS15169 Google LLC" -> "Google").
INFRA=$(curl -s --max-time 10 https://ipinfo.io/org | awk '{print $2}'| cut -d "." -f1)

if [ -z "$INFRA" ]; then
    INFRA="Unknown"
fi


# ==========================================================
#              SLACK FUNCTION
# ==========================================================

send_slack_alert() {

    local CHANNEL="$1"
    local MESSAGE="$2"

    if [ -z "${SLACK_WEBHOOK_URL:-}" ]; then
        echo "WARNING: SLACK_WEBHOOK_URL is not defined."
        echo "Slack alert was not sent."
        return
    fi

    curl -s -X POST \
        --data-urlencode "payload={\"channel\":\"${CHANNEL}\",\"username\":\"backupbot\",\"icon_emoji\":\":floppy_disk:\",\"text\":\"${MESSAGE}\"}" \
        "$SLACK_WEBHOOK_URL" > /dev/null
}


# ==========================================================
#              GET AVAILABLE DISK SPACE
# ==========================================================

get_available_disk_gb() {

    local CHECK_PATH="$1"

    df -BG "$CHECK_PATH" |
        awk 'NR==2 {
            gsub("G","",$4);
            print $4
        }'
}


# ==========================================================
#              GET DATABASE SIZE
# ==========================================================

get_database_size_gb() {

    local DB_SIZE_BYTES
    local DB_SIZE_GB

    DB_SIZE_BYTES=$(
        /usr/bin/mysql \
            -Nse "
            SELECT COALESCE(
                SUM(data_length + index_length),
                0
            )
            FROM information_schema.tables
            WHERE table_schema='${DB_NAME}';
            " 2>/dev/null
    )

    if ! [[ "$DB_SIZE_BYTES" =~ ^[0-9]+$ ]]; then
        return 1
    fi

    # Convert bytes to GB and round UP
    DB_SIZE_GB=$(( (DB_SIZE_BYTES + 1073741823) / 1073741824 ))

    echo "$DB_SIZE_GB"
}


# ==========================================================
#              GET WEB FILES SIZE
# ==========================================================

get_webfiles_size_gb() {

    local WEBFILES_BYTES
    local WEBFILES_GB

    WEBFILES_BYTES=$(
        du -sb "$WEBFILES_PATH" 2>/dev/null |
        awk '{print $1}'
    )

    if ! [[ "$WEBFILES_BYTES" =~ ^[0-9]+$ ]]; then
        return 1
    fi

    # Convert bytes to GB and round UP
    WEBFILES_GB=$(( (WEBFILES_BYTES + 1073741823) / 1073741824 ))

    echo "$WEBFILES_GB"
}


# ==========================================================
#              DATABASE BACKUP (returns 0=success, 1=failed)
# ==========================================================
# Sets DB_FAIL_REASON on failure, for use in the final summary message.

DB_FAIL_REASON=""

run_db_backup() {

    echo "--------------------------------------"
    echo "DATABASE BACKUP"
    echo "--------------------------------------"

    echo "Database: $DB_NAME"


    # Per-DB subfolder so retention cleanup can never match a
    # different, similarly-named database.
    DB_BACKUP_DIR="${DB_BACKUP_PATH%/}/Database_${DB_NAME}"

    if [ ! -d "$DB_BACKUP_DIR" ]; then

        mkdir -p "$DB_BACKUP_DIR"

        if [ $? -ne 0 ]; then

            DB_FAIL_REASON="Unable to create DB backup destination (${DB_BACKUP_DIR})"
            echo "$DB_FAIL_REASON"

            MESSAGE="*DATABASE BACKUP FAILED :x:*
*Infra:* ${INFRA}
*Server IP:* ${SERVER_IP}
*Server Name:* ${SERVER_NAME}
*DB Name:* ${DB_NAME}
*Status:* Database Backup Failed
*Date:* ${DATE}
*Reason:* ${DB_FAIL_REASON}"

            send_slack_alert "#platform-failed-alert" "$MESSAGE"
            return 1
        fi

    fi


    echo "Checking database size..."

    DB_SIZE_GB=$(get_database_size_gb)

    if [ $? -ne 0 ]; then

        DB_FAIL_REASON="Unable to determine database size for '${DB_NAME}'"
        echo "$DB_FAIL_REASON"

        MESSAGE="*DATABASE BACKUP FAILED :x:*
*Infra:* ${INFRA}
*Server IP:* ${SERVER_IP}
*Server Name:* ${SERVER_NAME}
*DB Name:* ${DB_NAME}
*Status:* Database Backup Failed
*Date:* ${DATE}
*Reason:* ${DB_FAIL_REASON}"

        send_slack_alert "#platform-failed-alert" "$MESSAGE"
        return 1
    fi

    echo "Database size (estimated): ${DB_SIZE_GB} GB"


    AVAILABLE_GB=$(get_available_disk_gb "$DB_BACKUP_DIR")
    REQUIRED_GB=$(( DB_SIZE_GB + DB_SIZE_GB / 2 + 1 ))

    echo "Available disk: ${AVAILABLE_GB} GB"
    echo "Required space (with buffer): ${REQUIRED_GB} GB"

    if ! [[ "$AVAILABLE_GB" =~ ^[0-9]+$ ]] || ! [[ "$REQUIRED_GB" =~ ^[0-9]+$ ]]; then

        DB_FAIL_REASON="Disk space values were not numeric (available='${AVAILABLE_GB}', required='${REQUIRED_GB}')"
        echo "$DB_FAIL_REASON"

        MESSAGE="*DATABASE BACKUP FAILED :x:*
*Infra:* ${INFRA}
*Server IP:* ${SERVER_IP}
*Server Name:* ${SERVER_NAME}
*DB Name:* ${DB_NAME}
*Status:* Database Backup Failed
*Date:* ${DATE}
*Reason:* ${DB_FAIL_REASON}"

        send_slack_alert "#platform-failed-alert" "$MESSAGE"
        return 1
    fi

    if [ "$AVAILABLE_GB" -le "$REQUIRED_GB" ]; then

        DB_FAIL_REASON="Not enough disk space (available ${AVAILABLE_GB}GB, required ~${REQUIRED_GB}GB)"
        echo "$DB_FAIL_REASON"

        MESSAGE="*DATABASE BACKUP FAILED :x:*
*Infra:* ${INFRA}
*Server IP:* ${SERVER_IP}
*Server Name:* ${SERVER_NAME}
*DB Name:* ${DB_NAME}
*Status:* Database Backup Failed
*Date:* ${DATE}
*Reason:* ${DB_FAIL_REASON}
*Database Size (est.):* ${DB_SIZE_GB} GB
*Available Disk:* ${AVAILABLE_GB} GB"

        send_slack_alert "#platform-failed-alert" "$MESSAGE"
        return 1
    fi

    echo "Database disk check passed."


    DB_DUMP_FILE="${DB_BACKUP_DIR}/${DB_NAME}_${BACKUP_TIMESTAMP}.sql.gz"
    DB_TMP_TARGET="$DB_DUMP_FILE"

    echo "Creating database backup..."

    DUMP_STDERR_FILE=$(mktemp)

    /usr/bin/mysqldump --single-transaction --quick --routines --triggers "$DB_NAME" 2>"$DUMP_STDERR_FILE" \
        | gzip > "$DB_DUMP_FILE"

    DUMP_RC="${PIPESTATUS[0]}"
    DUMP_ERR_TEXT=$(cat "$DUMP_STDERR_FILE" 2>/dev/null)
    rm -f "$DUMP_STDERR_FILE"

    if [ "$DUMP_RC" -ne 0 ]; then

        # Detect the specific "wrong/nonexistent DB name" case so the
        # alert says exactly that, instead of a generic dump failure.
        if echo "$DUMP_ERR_TEXT" | grep -qi "unknown database"; then
            DB_FAIL_REASON="Database '${DB_NAME}' does not exist (incorrect DB name)"
        elif [ -n "$DUMP_ERR_TEXT" ]; then
            DB_FAIL_REASON="mysqldump error: $(echo "$DUMP_ERR_TEXT" | tr '\n' ' ' | tr '"' "'")"
        else
            DB_FAIL_REASON="mysqldump failed (exit code ${DUMP_RC})"
        fi

        echo "Database backup FAILED: $DB_FAIL_REASON"

        MESSAGE="*DATABASE BACKUP FAILED :x:*
*Infra:* ${INFRA}
*Server IP:* ${SERVER_IP}
*Server Name:* ${SERVER_NAME}
*DB Name:* ${DB_NAME}
*Status:* Database Backup Failed
*Date:* ${DATE}
*Reason:* ${DB_FAIL_REASON}"

        send_slack_alert "#platform-failed-alert" "$MESSAGE"
        return 1
    fi

    DB_TMP_TARGET=""
    echo "Database backup completed:"
    echo "$DB_DUMP_FILE"


    if [ -n "$DB_RETENTION" ]; then

        echo "Applying DB retention: ${DB_RETENTION} days"

        find "$DB_BACKUP_DIR" \
            -maxdepth 1 \
            -type f \
            -name "${DB_NAME}_*.sql.gz" \
            -mtime +"$DB_RETENTION" \
            -delete

        echo "DB retention applied."

    else

        echo "DB retention is not defined."
        echo "No DB backups will be deleted."

    fi

    return 0
}


# ==========================================================
#              WEB FILES BACKUP (returns 0=success, 1=failed)
# ==========================================================

WEB_FAIL_REASON=""

run_web_backup() {

    echo ""
    echo "--------------------------------------"
    echo "WEB FILES BACKUP"
    echo "--------------------------------------"

    echo "Source: $WEBFILES_PATH"


    if [ ! -d "$WEBFILES_PATH" ]; then

        WEB_FAIL_REASON="Web-files directory does not exist (${WEBFILES_PATH})"
        echo "$WEB_FAIL_REASON"

        MESSAGE="*WEB FILES BACKUP FAILED :x:*
*Infra:* ${INFRA}
*Server IP:* ${SERVER_IP}
*Server Name:* ${SERVER_NAME}
*App Name:* $(basename "$(dirname "$WEBFILES_PATH")")
*Status:* Application Backup Failed
*Date:* ${DATE}
*Reason:* ${WEB_FAIL_REASON}"

        send_slack_alert "#platform-failed-alert" "$MESSAGE"
        return 1
    fi


    APP_NAME=$(basename "$(dirname "$WEBFILES_PATH")")

    echo "App Name: $APP_NAME"


    # Per-app subfolder so retention cleanup can't match another app.
    APP_BACKUP_DIR="${WEB_BACKUP_PATH%/}/Application_${APP_NAME}"

    if [ ! -d "$APP_BACKUP_DIR" ]; then

        mkdir -p "$APP_BACKUP_DIR"

        if [ $? -ne 0 ]; then

            WEB_FAIL_REASON="Unable to create web backup destination (${APP_BACKUP_DIR})"
            echo "$WEB_FAIL_REASON"

            MESSAGE="*WEB FILES BACKUP FAILED :x:*
*Infra:* ${INFRA}
*Server IP:* ${SERVER_IP}
*Server Name:* ${SERVER_NAME}
*App Name:* ${APP_NAME}
*Status:* Application Backup Failed
*Date:* ${DATE}
*Reason:* ${WEB_FAIL_REASON}"

            send_slack_alert "#platform-failed-alert" "$MESSAGE"
            return 1
        fi

    fi


    echo "Checking web-files size..."

    WEBFILES_GB=$(get_webfiles_size_gb)

    if [ $? -ne 0 ]; then

        WEB_FAIL_REASON="Unable to determine web-files size for '${WEBFILES_PATH}'"
        echo "$WEB_FAIL_REASON"

        MESSAGE="*WEB FILES BACKUP FAILED :x:*
*Infra:* ${INFRA}
*Server IP:* ${SERVER_IP}
*Server Name:* ${SERVER_NAME}
*App Name:* ${APP_NAME}
*Status:* Application Backup Failed
*Date:* ${DATE}
*Reason:* ${WEB_FAIL_REASON}"

        send_slack_alert "#platform-failed-alert" "$MESSAGE"
        return 1
    fi

    echo "Web-files size: ${WEBFILES_GB} GB"


    AVAILABLE_GB=$(get_available_disk_gb "$APP_BACKUP_DIR")
    REQUIRED_GB=$(( WEBFILES_GB + WEBFILES_GB / 10 + 1 ))

    echo "Available disk: ${AVAILABLE_GB} GB"
    echo "Required space (with buffer): ${REQUIRED_GB} GB"

    if ! [[ "$AVAILABLE_GB" =~ ^[0-9]+$ ]] || ! [[ "$REQUIRED_GB" =~ ^[0-9]+$ ]]; then

        WEB_FAIL_REASON="Disk space values were not numeric (available='${AVAILABLE_GB}', required='${REQUIRED_GB}')"
        echo "$WEB_FAIL_REASON"

        MESSAGE="*WEB FILES BACKUP FAILED :x:*
*Infra:* ${INFRA}
*Server IP:* ${SERVER_IP}
*Server Name:* ${SERVER_NAME}
*App Name:* ${APP_NAME}
*Status:* Application Backup Failed
*Date:* ${DATE}
*Reason:* ${WEB_FAIL_REASON}"

        send_slack_alert "#platform-failed-alert" "$MESSAGE"
        return 1
    fi

    if [ "$AVAILABLE_GB" -le "$REQUIRED_GB" ]; then

        WEB_FAIL_REASON="Not enough disk space (available ${AVAILABLE_GB}GB, required ~${REQUIRED_GB}GB)"
        echo "$WEB_FAIL_REASON"

        MESSAGE="*WEB FILES BACKUP FAILED :x:*
*Infra:* ${INFRA}
*Server IP:* ${SERVER_IP}
*Server Name:* ${SERVER_NAME}
*App Name:* ${APP_NAME}
*Status:* Application Backup Failed
*Date:* ${DATE}
*Reason:* ${WEB_FAIL_REASON}
*Web-files Size:* ${WEBFILES_GB} GB
*Available Disk:* ${AVAILABLE_GB} GB"

        send_slack_alert "#platform-failed-alert" "$MESSAGE"
        return 1
    fi

    echo "Web-files disk check passed."


    FILES_ARCHIVE="${APP_BACKUP_DIR}/${APP_NAME}_${BACKUP_TIMESTAMP}.tar.gz"
    WEB_TMP_TARGET="$FILES_ARCHIVE"

    # SELF-INCLUSION GUARD:
    # If the backup destination happens to live inside the very folder
    # being archived (e.g. backups stored under private_html itself),
    # tar would try to pack its own output (and past archives) into the
    # new archive, corrupting or endlessly growing it. This is detected
    # automatically (not hard-coded to any specific path) by resolving
    # both the app's backup subfolder and the DB's backup subfolder
    # relative to the source path, and excluding whichever ones land
    # inside it.
    TAR_EXCLUDES=()

    REL_APP=$(realpath -m --relative-to="$WEBFILES_PATH" "$APP_BACKUP_DIR" 2>/dev/null || echo "")
    if [ -n "$REL_APP" ] && [ "$REL_APP" != "." ] && [[ "$REL_APP" != ..* ]]; then
        echo "Note: backup destination is inside the source folder - excluding './${REL_APP}' from the archive."
        TAR_EXCLUDES+=(--exclude="./${REL_APP}")
    fi

    if [ -n "$DB_NAME" ] && [ -n "$DB_BACKUP_PATH" ]; then
        DB_DIR_CHECK="${DB_BACKUP_PATH%/}/${DB_NAME}"
        REL_DB=$(realpath -m --relative-to="$WEBFILES_PATH" "$DB_DIR_CHECK" 2>/dev/null || echo "")
        if [ -n "$REL_DB" ] && [ "$REL_DB" != "." ] && [[ "$REL_DB" != ..* ]]; then
            echo "Note: DB backup destination is inside the source folder - excluding './${REL_DB}' from the archive."
            TAR_EXCLUDES+=(--exclude="./${REL_DB}")
        fi
    fi

    echo "Creating web-files archive..."

    /usr/bin/tar \
        --warning=no-file-changed \
        "${TAR_EXCLUDES[@]}" \
        -czf "$FILES_ARCHIVE" \
        -C "$WEBFILES_PATH" .

    TAR_RC=$?

    if [ "$TAR_RC" -ge 2 ]; then

        WEB_FAIL_REASON="tar failed (exit code ${TAR_RC})"
        echo "Web-files backup FAILED: $WEB_FAIL_REASON"

        MESSAGE="*WEB FILES BACKUP FAILED :x:*
*Infra:* ${INFRA}
*Server IP:* ${SERVER_IP}
*Server Name:* ${SERVER_NAME}
*App Name:* ${APP_NAME}
*Status:* Application Backup Failed
*Date:* ${DATE}
*Reason:* ${WEB_FAIL_REASON}"

        send_slack_alert "#platform-failed-alert" "$MESSAGE"
        return 1

    elif [ "$TAR_RC" -eq 1 ]; then

        echo "Warning: some files changed while being archived. Archive was still created."

    fi

    WEB_TMP_TARGET=""
    echo "Web-files backup completed:"
    echo "$FILES_ARCHIVE"


    if [ -n "$FILE_RETENTION" ]; then

        echo "Applying file retention: ${FILE_RETENTION} days"

        find "$APP_BACKUP_DIR" \
            -maxdepth 1 \
            -type f \
            -name "${APP_NAME}_*.tar.gz" \
            -mtime +"$FILE_RETENTION" \
            -delete

        echo "File retention applied."

    else

        echo "File retention is not defined."
        echo "No web-files backups will be deleted."

    fi

    return 0
}


# ==========================================================
#              START
# ==========================================================

echo "======================================"
echo "       BACKUP PROCESS STARTED"
echo "======================================"

echo "Infra:      $INFRA"
echo "Server:     $SERVER_NAME"
echo "Server IP:  $SERVER_IP"
echo ""

DB_STATUS="skipped"
WEB_STATUS="skipped"

if [ -n "$DB_NAME" ]; then
    if run_db_backup; then
        DB_STATUS="success"
    else
        DB_STATUS="failed"
    fi
fi

# Web-files backup always runs (if -w was given) regardless of whether
# the DB backup above succeeded or failed.
if [ -n "$WEBFILES_PATH" ]; then
    if run_web_backup; then
        WEB_STATUS="success"
    else
        WEB_STATUS="failed"
    fi
fi


# ==========================================================
#              FINAL SUMMARY
# ==========================================================

echo ""
echo "======================================"
echo "       BACKUP PROCESS FINISHED"
echo "======================================"
echo "DB Status:  ${DB_STATUS}"
echo "Web Status: ${WEB_STATUS}"

OVERALL_FAILED=0
if [ "$DB_STATUS" = "failed" ] || [ "$WEB_STATUS" = "failed" ]; then
    OVERALL_FAILED=1
fi

if [ "$OVERALL_FAILED" -eq 0 ]; then

    MESSAGE="*Backup Successful :white_check_mark:*
*Infra:* ${INFRA}
*Server IP:* ${SERVER_IP}
*Server Name:* ${SERVER_NAME}
*Date:* ${DATE}"

    if [ "$DB_STATUS" = "success" ]; then
        MESSAGE="${MESSAGE}
*DB Name:* ${DB_NAME}"
    fi

    if [ "$WEB_STATUS" = "success" ]; then
        MESSAGE="${MESSAGE}
*App Name:* ${APP_NAME:-}"
    fi

    if [ -n "$DB_RETENTION" ]; then
        MESSAGE="${MESSAGE}
*DB Retention:* ${DB_RETENTION} days"
    fi

    if [ -n "$FILE_RETENTION" ]; then
        MESSAGE="${MESSAGE}
*File Retention:* ${FILE_RETENTION} days"
    fi

    send_slack_alert "#platform-success-alert" "$MESSAGE"
    exit 0

else

    MESSAGE="*Backup Completed With Errors :warning:*
*Infra:* ${INFRA}
*Server IP:* ${SERVER_IP}
*Server Name:* ${SERVER_NAME}
*Date:* ${DATE}"

    if [ -n "$DB_NAME" ]; then
        if [ "$DB_STATUS" = "success" ]; then
            MESSAGE="${MESSAGE}
*DB Backup (${DB_NAME}):* Completed"
        else
            MESSAGE="${MESSAGE}
*DB Backup (${DB_NAME}):* FAILED - ${DB_FAIL_REASON}"
        fi
    fi

    if [ -n "$WEBFILES_PATH" ]; then
        if [ "$WEB_STATUS" = "success" ]; then
            MESSAGE="${MESSAGE}
*Web Files Backup (${APP_NAME:-unknown}):* Completed"
        else
            MESSAGE="${MESSAGE}
*Web Files Backup:* FAILED - ${WEB_FAIL_REASON}"
        fi
    fi

    send_slack_alert "#platform-failed-alert" "$MESSAGE"
    exit 1

fi
