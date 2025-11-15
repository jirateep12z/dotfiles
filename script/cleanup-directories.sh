#!/usr/bin/env bash

if [[ -z "${BASH_VERSINFO:-}" || "${BASH_VERSINFO[0]}" -lt 4 ]]; then
  echo "Error: This script requires bash 4+ (detected: ${BASH_VERSION:-unknown}). On macOS: brew install bash" >&2
  exit 1
fi

shopt -s dotglob

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UTILS_DIR="$SCRIPT_DIR/utils"
if [[ ! -f "$UTILS_DIR/file.sh" || ! -f "$UTILS_DIR/logger.sh" || ! -f "$UTILS_DIR/progress.sh" ]]; then
  UTILS_DIR="$SCRIPT_DIR/../utils/shell"
fi
readonly UTILS_DIR
readonly SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
readonly SYSTEM_OS_TYPE="$(uname -s)"
readonly OS_PATTERN_SUPPORTED="^(Darwin|Linux|MINGW|MSYS|CYGWIN)"

source "$UTILS_DIR/file.sh" 2>/dev/null || {
  echo "Error: Cannot load file.sh utility" >&2
  exit 1
}
source "$UTILS_DIR/progress.sh" 2>/dev/null || {
  echo "Error: Cannot load progress.sh utility" >&2
  exit 1
}
source "$UTILS_DIR/logger.sh" 2>/dev/null || {
  echo "Error: Cannot load logger.sh utility" >&2
  exit 1
}

declare CLEANUP_DRY_RUN=true
declare CLEANUP_MIN_AGE_DAYS=0
declare CLEANUP_SHOW_PROGRESS=true
declare -a CLEANUP_EXCLUDE_PATTERNS=()
declare CLEANUP_MIN_SIZE_BYTES=0
declare CLEANUP_INTERACTIVE=false
declare CLEANUP_QUIET_MODE=false
declare -a CLEANUP_FILE_EXTENSIONS=()
declare CLEANUP_ONLY_EXTENSIONS=false

declare DRY_RUN=$CLEANUP_DRY_RUN
declare MIN_AGE_DAYS=$CLEANUP_MIN_AGE_DAYS
declare SHOW_PROGRESS=$CLEANUP_SHOW_PROGRESS
declare -a EXCLUDE_PATTERNS=()
declare TOTAL_SIZE_CLEANED=0
declare TOTAL_FILES_CLEANED=0
declare -a DRY_RUN_ITEMS=()
declare -a DRY_RUN_SIZES=()
declare -a PROCESSED_DIRECTORIES=()
declare MIN_SIZE_BYTES=$CLEANUP_MIN_SIZE_BYTES
declare INTERACTIVE=$CLEANUP_INTERACTIVE
declare QUIET_MODE=$CLEANUP_QUIET_MODE

readonly ITEM_BATCH_SIZE=200
readonly DELETION_PROGRESS_STEP=500
readonly PROGRESS_INTERVAL_SECONDS=1
readonly MINUTES_PER_DAY=1440
readonly FOLDER_SIZE_LABEL="folder"

ValidateSystemEnvironment() {
  if [[ ! "${SYSTEM_OS_TYPE}" =~ ${OS_PATTERN_SUPPORTED} ]]; then
    LogError "Unsupported OS: ${SYSTEM_OS_TYPE}"
    return 1
  fi
  LogInfo "OS detected: ${SYSTEM_OS_TYPE}"
  return 0
}

ShowUsage() {
  cat << EOF
Usage: $SCRIPT_NAME [OPTIONS]

Directory Cleanup Script - Clean temporary files and directories safely

OPTIONS:
  -h, --help              Show this help message
  -f, --force             Force cleanup (disable dry run)
  -a, --age DAYS          Only clean files older than DAYS (default: 0)
  -s, --min-size SIZE     Only clean files larger than SIZE (e.g., 10M, 1G)
  -e, --exclude PATTERN   Exclude files matching PATTERN (can be used multiple times)
  -i, --interactive       Interactive mode (select directories to clean)
  -q, --quiet             Suppress log output
  --ext EXTENSION         Only delete files with this extension (can be used multiple times)
                          Examples: --ext .log --ext .tmp

EXAMPLES:
  $SCRIPT_NAME                           # Dry run with default settings
  $SCRIPT_NAME --force                   # Actually perform cleanup
  $SCRIPT_NAME --force --age 30          # Clean files older than 30 days
  $SCRIPT_NAME --force --min-size 100M   # Clean files larger than 100MB
  $SCRIPT_NAME --force --interactive     # Interactive mode
EOF
}

ConvertSizeToBytes() {
  if [[ ! "${1^^}" =~ ^([0-9]+)([KMG]?)B?$ ]]; then
    return 1
  fi
  local size_number=$((10#${BASH_REMATCH[1]}))
  case "${BASH_REMATCH[2]}" in
    K) echo $((size_number * 1024)) ;;
    M) echo $((size_number * 1024 * 1024)) ;;
    G) echo $((size_number * 1024 * 1024 * 1024)) ;;
    *) echo "$size_number" ;;
  esac
}

ParseArguments() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h|--help)
        ShowUsage
        exit 0
        ;;
      -f|--force)
        DRY_RUN=false
        shift
        ;;
      -a|--age)
        if [[ $# -lt 2 || -z "$2" ]]; then
          LogError "--age requires a value"
          exit 1
        fi
        if [[ ! "$2" =~ ^[0-9]+$ ]]; then
          LogError "--age must be a whole number of days, for example: --age 30"
          exit 1
        fi
        MIN_AGE_DAYS=$((10#$2))
        shift 2
        ;;
      -s|--min-size)
        if [[ $# -lt 2 || -z "$2" ]]; then
          LogError "--min-size requires a value"
          exit 1
        fi
        if ! MIN_SIZE_BYTES=$(ConvertSizeToBytes "$2"); then
          LogError "--min-size must be a whole number with an optional unit, for example: --min-size 10M"
          exit 1
        fi
        shift 2
        ;;
      -e|--exclude)
        if [[ $# -lt 2 || -z "$2" ]]; then
          LogError "--exclude requires a value"
          exit 1
        fi
        EXCLUDE_PATTERNS+=("$2")
        shift 2
        ;;
      -i|--interactive)
        INTERACTIVE=true
        shift
        ;;
      -q|--quiet)
        QUIET_MODE=true
        shift
        ;;
      --ext)
        if [[ $# -lt 2 || -z "$2" ]]; then
          LogError "--ext requires a value"
          exit 1
        fi
        CLEANUP_FILE_EXTENSIONS+=("$2")
        CLEANUP_ONLY_EXTENSIONS=true
        shift 2
        ;;
      *)
        LogError "Unknown option: $1"
        ShowUsage
        exit 1
        ;;
    esac
  done
}

QuietLogInfo() {
  if [[ "$QUIET_MODE" != "true" ]]; then
    LogInfo "$@"
  fi
}

QuietLogWarning() {
  if [[ "$QUIET_MODE" != "true" ]]; then
    LogWarning "$@"
  fi
}

QuietLogSuccess() {
  if [[ "$QUIET_MODE" != "true" ]]; then
    LogSuccess "$@"
  fi
}

QuietLogKeyValue() {
  if [[ "$QUIET_MODE" != "true" ]]; then
    LogKeyValue "$@"
  fi
}

ShouldExclude() {
  local file_name="${1##*/}"
  local match_status=1
  local pattern
  shopt -s nocasematch
  for pattern in "${EXCLUDE_PATTERNS[@]}"; do
    if [[ "$file_name" == $pattern ]]; then
      match_status=0
      break
    fi
  done
  shopt -u nocasematch
  return "$match_status"
}

ShouldCleanByExtension() {
  local file="$1"
  local dir_extensions="$2"
  if [[ -n "$dir_extensions" ]]; then
    local filename="${file##*/}"
    IFS=',' read -ra ext_array <<< "$dir_extensions"
    for ext in "${ext_array[@]}"; do
      ext="${ext#"${ext%%[![:space:]]*}"}"
      ext="${ext%"${ext##*[![:space:]]}"}"
      if [[ "$filename" == $ext ]]; then
        return 0
      fi
    done
    return 1
  fi
  if [[ "$CLEANUP_ONLY_EXTENSIONS" != "true" || ${#CLEANUP_FILE_EXTENSIONS[@]} -eq 0 ]]; then
    return 0
  fi
  local filename="${file##*/}"
  for ext in "${CLEANUP_FILE_EXTENSIONS[@]}"; do
    if [[ "$filename" == *"$ext" ]]; then
      return 0
    fi
  done
  return 1
}

SelectDirectoriesInteractive() {
  local available_dirs=("$@")
  local selected_dirs=()
  local idx=1
  QuietLogInfo "Available directories:" >&2
  for dir in "${available_dirs[@]}"; do
    printf "%2d. %s\n" "$idx" "$dir" >&2
    ((idx++))
  done
  read -p "Enter directory numbers to clean (comma-separated, or 'all'): " -r selection
  if [[ "$selection" == "all" ]]; then
    selected_dirs=("${available_dirs[@]}")
  else
    IFS=',' read -ra indices <<< "$selection"
    for i in "${indices[@]}"; do
      i="${i#"${i%%[![:space:]]*}"}"
      i="${i%"${i##*[![:space:]]}"}"
      if [[ "$i" =~ ^[0-9]+$ ]] && [[ $i -ge 1 ]] && [[ $i -le ${#available_dirs[@]} ]]; then
        selected_dirs+=("${available_dirs[$((i-1))]}")
      fi
    done
  fi
  printf '%s\n' "${selected_dirs[@]}"
}

IsProgressVisible() {
  [[ "$SHOW_PROGRESS" == "true" && "$QUIET_MODE" != "true" ]]
}

WasDirectoryProcessed() {
  local directory_path="$1"
  local processed_path
  for processed_path in "${PROCESSED_DIRECTORIES[@]}"; do
    if [[ "$directory_path" -ef "$processed_path" ]]; then
      return 0
    fi
  done
  return 1
}

HasFiles() {
  local first_file
  first_file=$(find "$1" -type f -print 2>/dev/null | head -n 1)
  [[ -n "$first_file" ]]
}

ListCandidateItems() {
  local directory_path="$1"
  local -a find_filters=()
  if [[ "$MIN_AGE_DAYS" -gt 0 ]]; then
    find_filters+=(-mmin "+$((MIN_AGE_DAYS * MINUTES_PER_DAY))")
  fi
  if [[ "$MIN_SIZE_BYTES" -gt 0 ]]; then
    find_filters+=(-size "+$((MIN_SIZE_BYTES - 1))c")
  fi
  find "$directory_path" -mindepth 1 -maxdepth 1 "${find_filters[@]}" -print0 2>/dev/null
}

ShouldCleanItem() {
  local item="$1"
  local dir_extensions="$2"
  if [[ "$MIN_AGE_DAYS" -gt 0 || "$MIN_SIZE_BYTES" -gt 0 ]] && [[ ! -f "$item" || ! -r "$item" ]]; then
    return 1
  fi
  ! ShouldExclude "$item" && ShouldCleanByExtension "$item" "$dir_extensions"
}

RecordDryRunItems() {
  local -a stat_arguments=(-c '%s %n')
  if ! stat "${stat_arguments[@]}" / &> /dev/null; then
    stat_arguments=(-f '%z %N')
  fi
  local -A size_by_path=()
  local batch_start stat_line
  for ((batch_start = 1; batch_start <= $#; batch_start += ITEM_BATCH_SIZE)); do
    while IFS= read -r stat_line; do
      size_by_path["${stat_line#* }"]="${stat_line%% *}"
    done < <(stat "${stat_arguments[@]}" -- "${@:batch_start:ITEM_BATCH_SIZE}" 2>/dev/null)
    if IsProgressVisible; then
      ShowProgress "$((batch_start + ITEM_BATCH_SIZE - 1))" "$#" "Measuring"
    fi
  done
  if IsProgressVisible; then
    ClearProgress "true" "true"
  fi
  local item item_size
  local file_bytes=0
  local folder_count=0
  for item in "$@"; do
    if [[ -d "$item" && ! -L "$item" ]]; then
      item_size="$FOLDER_SIZE_LABEL"
      folder_count=$((folder_count + 1))
    else
      item_size="${size_by_path["$item"]:-0}"
      file_bytes=$((file_bytes + item_size))
    fi
    DRY_RUN_ITEMS+=("$item")
    DRY_RUN_SIZES+=("$item_size")
  done
  QuietLogWarning "DRY RUN: Would clean $# items ($(FormatBytes $file_bytes 2) in files, $folder_count folders not measured)"
}

GetFreeBytes() {
  df -Pk -- "$1" 2>/dev/null | awk 'NR == 2 { printf "%.0f\n", $4 * 1024 }'
}

RemoveItems() {
  local batch_start
  for ((batch_start = 1; batch_start <= $#; batch_start += ITEM_BATCH_SIZE)); do
    rm -rfv -- "${@:batch_start:ITEM_BATCH_SIZE}" 2>/dev/null
  done
}

ShowDeletionCount() {
  local started_at=$SECONDS
  local deleted_count=0
  local latest_count read_status
  awk -v step="$DELETION_PROGRESS_STEP" 'NR % step == 0 { print NR; fflush() }' |
    while true; do
      read -r -t "$PROGRESS_INTERVAL_SECONDS" latest_count
      read_status=$?
      if [[ "$read_status" -eq 0 ]]; then
        deleted_count="$latest_count"
      elif [[ "$read_status" -le 128 ]]; then
        break
      fi
      printf '\rDeleted %d files and folders (%ds)' "$deleted_count" "$((SECONDS - started_at))"
    done
}

CleanItems() {
  local directory_path="$1"
  shift
  local free_bytes_before free_bytes_after
  free_bytes_before=$(GetFreeBytes "$directory_path")
  if IsProgressVisible; then
    RemoveItems "$@" | ShowDeletionCount
    ClearProgress "true" "true"
  else
    RemoveItems "$@" > /dev/null
  fi
  free_bytes_after=$(GetFreeBytes "$directory_path")
  local freed_bytes=$((free_bytes_after - free_bytes_before))
  if [[ "$freed_bytes" -lt 0 ]]; then
    freed_bytes=0
  fi
  local failed_items=0
  local item
  for item in "$@"; do
    if [[ -e "$item" || -L "$item" ]]; then
      failed_items=$((failed_items + 1))
    fi
  done
  local cleaned_items=$(($# - failed_items))
  TOTAL_FILES_CLEANED=$((TOTAL_FILES_CLEANED + cleaned_items))
  TOTAL_SIZE_CLEANED=$((TOTAL_SIZE_CLEANED + freed_bytes))
  if [[ "$failed_items" -gt 0 ]]; then
    QuietLogWarning "Cleaned $cleaned_items items, failed: $failed_items ($(FormatBytes $freed_bytes 2))"
  else
    QuietLogSuccess "Cleaned $cleaned_items items ($(FormatBytes $freed_bytes 2))"
  fi
}

DeleteDirectoryContents() {
  local directory_path="$1"
  local description="${2:-}"
  local dir_extensions="${3:-}"
  if [[ ! -d "$directory_path" ]]; then
    QuietLogWarning "Directory not found: $directory_path"
    return 1
  fi
  if WasDirectoryProcessed "$directory_path"; then
    return 0
  fi
  PROCESSED_DIRECTORIES+=("$directory_path")
  if ! HasFiles "$directory_path"; then
    QuietLogInfo "Directory is empty: $directory_path"
    return 0
  fi
  QuietLogInfo "Processing: $directory_path"
  if [[ -n "$description" ]]; then
    QuietLogInfo "Description: $description"
  fi
  local -a items=()
  local item
  while IFS= read -r -d '' item; do
    if ShouldCleanItem "$item" "$dir_extensions"; then
      items+=("$item")
    fi
  done < <(ListCandidateItems "$directory_path")
  if [[ "$DRY_RUN" == "true" ]]; then
    RecordDryRunItems "${items[@]}"
  else
    CleanItems "$directory_path" "${items[@]}"
  fi
  return 0
}

DeleteFile() {
  local file_path="$1"
  local description="${2:-}"
  if [[ ! -f "$file_path" ]]; then
    QuietLogWarning "File not found: $file_path"
    return 1
  fi
  local file_size=$(GetFileSize "$file_path")
  QuietLogInfo "Processing file: $file_path ($(FormatBytes $file_size 2))"
  if [[ -n "$description" ]]; then
    QuietLogInfo "  Description: $description"
  fi
  if ShouldExclude "$file_path"; then
    QuietLogInfo "Excluded: $file_path"
    return 0
  fi
  if ! ShouldCleanByExtension "$file_path" ""; then
    QuietLogInfo "Skipped (not matching extension filter): $file_path"
    return 0
  fi
  if [[ "$MIN_AGE_DAYS" -gt 0 ]]; then
    if ! CheckFileAge "$file_path" "$MIN_AGE_DAYS" "days"; then
      QuietLogInfo "Skipped (too new): $file_path"
      return 0
    fi
  fi
  if [[ "$DRY_RUN" == "true" ]]; then
    QuietLogWarning "Would delete: $file_path"
    DRY_RUN_ITEMS+=("$file_path")
    DRY_RUN_SIZES+=("$file_size")
  else
    if rm -rf "$file_path" 2>/dev/null; then
      QuietLogSuccess "Deleted: $file_path"
      TOTAL_FILES_CLEANED=$((TOTAL_FILES_CLEANED + 1))
      TOTAL_SIZE_CLEANED=$((TOTAL_SIZE_CLEANED + file_size))
    else
      LogError "Failed to delete: $file_path"
      return 1
    fi
  fi
  return 0
}

CleanupMacOS() {
  declare -A macos_dirs=(
    ["$HOME/Downloads"]="Downloaded files|"
    ["$HOME/Desktop"]="Desktop files|*.png,*.jpg,*.jpeg,*.gif,*.webp,*.heic"
    ["$HOME/Movies"]="Movie files|"
    ["$HOME/Music"]="Music files|"
    ["$HOME/Library/Application Support/obs-studio/logs"]="OBS Studio logs|"
    ["$HOME/Library/Application Support/obs-studio/profiler_data"]="OBS Studio profiler data|"
    ["$HOME/Library/Caches"]="Application caches|"
    ["$HOME/Library/Logs"]="Application logs|"
    ["$HOME/.Trash"]="Trash|"
    ["/tmp"]="Temporary files|"
  )
  local dirs_to_clean=()
  if [[ "$INTERACTIVE" == "true" ]]; then
    for dir_path in "${!macos_dirs[@]}"; do
      if [[ -d "$dir_path" ]]; then
        IFS='|' read -r description extensions <<< "${macos_dirs[$dir_path]}"
        dirs_to_clean+=("$dir_path|$description|$extensions")
      fi
    done
    readarray -t selected < <(SelectDirectoriesInteractive "${dirs_to_clean[@]}")
    for entry in "${selected[@]}"; do
      IFS='|' read -r dir_path description extensions <<< "$entry"
      DeleteDirectoryContents "$dir_path" "$description" "$extensions"
    done
  else
    for dir_path in "${!macos_dirs[@]}"; do
      if [[ -d "$dir_path" ]]; then
        IFS='|' read -r description extensions <<< "${macos_dirs[$dir_path]}"
        DeleteDirectoryContents "$dir_path" "$description" "$extensions"
      fi
    done
  fi
}

CleanupWindows() {
  declare -A windows_dirs=(
    ["$HOME/Downloads"]="Downloaded files|"
    ["$HOME/Videos"]="Video files|"
    ["$HOME/Music"]="Music files|"
    ["$HOME/Pictures/Screenshots"]="Screenshot files|*.png,*.jpg,*.jpeg,*.gif,*.webp,*.bmp"
    ["$HOME/scoop/apps/obs-studio/current/config/obs-studio/logs"]="Log files|"
    ["$HOME/scoop/apps/obs-studio/current/config/obs-studio/profiler_data"]="Profile data files|"
    ["$HOME/AppData/Local/Temp"]="Temporary files|"
    ["$TEMP"]="System temporary files|"
  )
  local dirs_to_clean=()
  if [[ "$INTERACTIVE" == "true" ]]; then
    for dir_path in "${!windows_dirs[@]}"; do
      if [[ -d "$dir_path" ]]; then
        IFS='|' read -r description extensions <<< "${windows_dirs[$dir_path]}"
        dirs_to_clean+=("$dir_path|$description|$extensions")
      fi
    done
    readarray -t selected < <(SelectDirectoriesInteractive "${dirs_to_clean[@]}")
    for entry in "${selected[@]}"; do
      IFS='|' read -r dir_path description extensions <<< "$entry"
      DeleteDirectoryContents "$dir_path" "$description" "$extensions"
    done
  else
    for dir_path in "${!windows_dirs[@]}"; do
      if [[ -d "$dir_path" ]]; then
        IFS='|' read -r description extensions <<< "${windows_dirs[$dir_path]}"
        DeleteDirectoryContents "$dir_path" "$description" "$extensions"
      fi
    done
  fi
}

CleanupLinux() {
  declare -A linux_dirs=(
    ["$HOME/Downloads"]="Downloaded files|"
    ["$HOME/Pictures/Screenshots"]="Screenshot files|*.png,*.jpg,*.jpeg,*.gif,*.webp,*.bmp"
    ["$HOME/.config/obs-studio/logs"]="OBS Studio logs|"
    ["$HOME/.config/obs-studio/profiler_data"]="OBS Studio profiler data|"
    ["$HOME/.cache"]="User cache|"
    ["/tmp"]="Temporary files|"
    ["/var/tmp"]="Variable temporary files|"
  )
  local dirs_to_clean=()
  if [[ "$INTERACTIVE" == "true" ]]; then
    for dir_path in "${!linux_dirs[@]}"; do
      if [[ -d "$dir_path" ]]; then
        IFS='|' read -r description extensions <<< "${linux_dirs[$dir_path]}"
        dirs_to_clean+=("$dir_path|$description|$extensions")
      fi
    done
    readarray -t selected < <(SelectDirectoriesInteractive "${dirs_to_clean[@]}")
    for entry in "${selected[@]}"; do
      IFS='|' read -r dir_path description extensions <<< "$entry"
      DeleteDirectoryContents "$dir_path" "$description" "$extensions"
    done
  else
    for dir_path in "${!linux_dirs[@]}"; do
      if [[ -d "$dir_path" ]]; then
        IFS='|' read -r description extensions <<< "${linux_dirs[$dir_path]}"
        DeleteDirectoryContents "$dir_path" "$description" "$extensions"
      fi
    done
  fi
}

PrintDryRunSummary() {
  if [[ "$DRY_RUN" != "true" || ${#DRY_RUN_ITEMS[@]} -eq 0 ]]; then
    return
  fi
  QuietLogInfo "Items that would be deleted (dry run):"
  local item_index
  for item_index in "${!DRY_RUN_ITEMS[@]}"; do
    printf '%s\t%s\n' "${DRY_RUN_SIZES[item_index]}" "${DRY_RUN_ITEMS[item_index]}"
  done | awk -F '\t' '
    function FormatSize(bytes) {
      if (bytes !~ /^[0-9]+$/) return bytes
      if (bytes < 1024) return bytes "B"
      if (bytes < 1048576) return sprintf("%.2fKB", bytes / 1024)
      if (bytes < 1073741824) return sprintf("%.2fMB", bytes / 1048576)
      return sprintf("%.2fGB", bytes / 1073741824)
    }
    { printf "%2d. %s (%s)\n", NR, substr($0, length($1) + 2), FormatSize($1) }'
}

Main() {
  ParseArguments "$@"
  if ! ValidateSystemEnvironment; then
    exit 1
  fi
  if [[ "$DRY_RUN" == "true" ]]; then
    if [[ "$QUIET_MODE" != "true" ]]; then
      LogWarning "Running in DRY RUN mode - no files will be deleted"
      LogInfo "Use --force to actually perform cleanup"
    fi
  else
    if [[ "$QUIET_MODE" != "true" ]]; then
      LogWarning "Running in FORCE mode - files will be deleted!"
    fi
  fi
  if [[ "$MIN_AGE_DAYS" -gt 0 && "$QUIET_MODE" != "true" ]]; then
    LogInfo "Minimum file age: $MIN_AGE_DAYS days"
  fi
  if [[ ${#EXCLUDE_PATTERNS[@]} -gt 0 && "$QUIET_MODE" != "true" ]]; then
    LogInfo "Exclude patterns: ${EXCLUDE_PATTERNS[*]}"
  fi
  if [[ ${#CLEANUP_FILE_EXTENSIONS[@]} -gt 0 && "$QUIET_MODE" != "true" ]]; then
    LogInfo "File extensions filter: ${CLEANUP_FILE_EXTENSIONS[*]}"
  fi
  case "${SYSTEM_OS_TYPE}" in
    "Darwin")
      CleanupMacOS
      ;;
    "Linux")
      CleanupLinux
      ;;
    MINGW*|MSYS*|CYGWIN*)
      CleanupWindows
      ;;
  esac
  if [[ "$QUIET_MODE" != "true" ]]; then
    if [[ "$DRY_RUN" == "true" ]]; then
      LogInfo "Mode: DRY RUN (no changes made)"
    else
      LogInfo "Mode: FORCE (changes applied)"
      LogKeyValue "Files cleaned" "$TOTAL_FILES_CLEANED"
      LogKeyValue "Space freed" "$(FormatBytes $TOTAL_SIZE_CLEANED 2)"
    fi
  fi
  PrintDryRunSummary
  if [[ "$DRY_RUN" == "true" ]]; then
    if [[ "$QUIET_MODE" != "true" ]]; then
      LogWarning "This was a dry run. Use --force to actually clean files."
    fi
  else
    if [[ "$QUIET_MODE" != "true" ]]; then
      LogSuccess "Cleanup completed successfully!"
    fi
  fi
}

Main "$@"
