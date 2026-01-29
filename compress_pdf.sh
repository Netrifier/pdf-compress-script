#!/usr/bin/env bash

set -o pipefail

TARGET_MB=5
CUSTOM_DPI=""
CUSTOM_QUALITY=""
COLOR_MODE="auto"
IMG_FORMAT="png"
PAGE_SIZE="A4"
SUFFIX="optimized"

MAX_THREADS=$(nproc 2>/dev/null || echo 4)
THREADS="$MAX_THREADS"

# UI Colors
BOLD=$(tput bold)
RESET=$(tput sgr0)
RED=$(tput setaf 1)
GREEN=$(tput setaf 2)
YELLOW=$(tput setaf 3)
BLUE=$(tput setaf 4)

TMPROOT=$(mktemp -d)
trap cleanup EXIT INT TERM
UI_DONE=0

cleanup() {
	rm -rf "$TMPROOT"
	tput cnorm >&2
	echo "" >&2
}

usage() {
	echo "${BOLD}Usage:${RESET} $(basename "$0") [options] [file1.pdf ...]"
	echo "  -s <MB>     Target size in MB (default: ${TARGET_MB})"
	echo "  -d <DPI>    Force specific DPI"
	echo "  -q <0-100>  Force specific quality (0-100)"
	echo "  -p <a4|o>   Page size: 'orginal' or 'A4' (default: A4)"
	echo "  -m <c|g>    'color'(c), 'gray'(g) (default: ${COLOR_MODE})"
	echo "  -f <j|p>    Image format: 'jpg'(j) or 'png'(p) (default: ${IMG_FORMAT})"
	echo "  -t <int>    Parallel threads (default: ${THREADS})"
	echo "  -u <suffix> Suffix for output file (default: ${SUFFIX})"
	exit 1
}

while getopts ":s:d:q:p:m:f:t:u:" opt; do
	case "$opt" in
	s)
		if ! [[ "$OPTARG" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
			echo "Invalid size value for -s: '$OPTARG'" >&2
			usage
		fi
		TARGET_MB="$OPTARG"
		;;
	m)
		case "$OPTARG" in
		gray | g) COLOR_MODE="gray" ;;
		color | c) COLOR_MODE="color" ;;
		*)
			echo "Invalid option for -m: '$OPTARG'" >&2
			usage
			;;
		esac
		;;
	d)
		if ! [[ "$OPTARG" =~ ^[0-9]+$ ]]; then
			echo "Invalid DPI for -d: '$OPTARG'" >&2
			usage
		fi
		CUSTOM_DPI="$OPTARG"
		;;
	q)
		if ! [[ "$OPTARG" =~ ^[0-9]+$ ]] || [ "$OPTARG" -lt 0 ] || [ "$OPTARG" -gt 100 ]; then
			echo "Invalid quality for -q: '$OPTARG' (must be 0-100)" >&2
			usage
		fi
		CUSTOM_QUALITY="$OPTARG"
		;;
	p)
		case "$OPTARG" in
		a4 | A4) PAGE_SIZE="A4" ;;
		*) PAGE_SIZE="default" ;;
		esac
		;;
	f)
		case "$OPTARG" in
		jpg | j) IMG_FORMAT="jpg" ;;
		png | p) IMG_FORMAT="png" ;;
		*)
			echo "Invalid option for -f: '$OPTARG'" >&2
			usage
			;;
		esac
		;;
	t)
		if ! [[ "$OPTARG" =~ ^[0-9]+$ ]]; then
			echo "Invalid thread count for -t: '$OPTARG'" >&2
			usage
		fi
		if [ "$OPTARG" -lt 1 ]; then
			THREADS=1
		elif [ "$OPTARG" -gt "$MAX_THREADS" ]; then
			echo "Thread count is greater than the number of available cores. Using $MAX_THREADS threads." >&2
			THREADS="$MAX_THREADS"
		else
			THREADS="$OPTARG"
		fi
		;;
	u) SUFFIX="$OPTARG" ;;
	*)
		echo "Unknown option: -$OPTARG" >&2
		usage
		;;
	esac
done
shift $((OPTIND - 1))

[ $# -lt 1 ] && usage

TARGET_BYTES=$((TARGET_MB * 1024 * 1024))

check_deps() {
	local missing=0
	for cmd in gs convert img2pdf pdfinfo pdfimages tput; do # convert or magick
		if ! command -v "$cmd" >/dev/null; then
			log "error" "Missing dependency: $cmd"
			missing=1
		fi
	done

	[ $missing -eq 1 ] && exit 2
}

CURRENT_STEP=""
CURRENT_PROGRESS=0
BAR_WIDTH=40

draw_progress_bar() {
	((UI_DONE)) && return
	local msg="$1"
	local pct="${2:-0}"
	local fill=$((pct * BAR_WIDTH / 100))

	local bar_str
	bar_str=$(printf "%${BAR_WIDTH}s")
	local bar="[${bar_str// /#}]"
	bar="[${bar:1:fill}${bar_str:fill}]"

	{
		tput sc
		tput cup "$(tput lines)" 0
		printf "${BLUE}%-15s${RESET} %s ${BOLD}%3d%%${RESET} %s" "$CURRENT_STEP" "$bar" "$pct" "$msg"
		tput el
		tput rc
	} >&2
}

log() {
	case "${1:-}" in
	w | warn) col=$YELLOW label="WARN" ;;
	e | error) col=$RED label="ERROR" ;;
	*) col=$GREEN label="LOG" ;;
	esac

	{
		tput sc
		tput cup $(($(tput lines) - 1)) 0
		tput el
		echo "${col}[${label}]${RESET} $2"
		tput rc
	} >&2
	draw_progress_bar "$CURRENT_STEP" "$CURRENT_PROGRESS"
}

update_progress() {
	CURRENT_STEP="$1"
	CURRENT_PROGRESS="$2"
	msg=${3:-""}
	draw_progress_bar "$msg" "$CURRENT_PROGRESS"
}

clean_terminal() {
	UI_DONE=1
	{
		tput cup "$(tput lines)" 0
		tput el
		tput cnorm
	} >&2
}

get_a4_geometry() {
	local dpi="$1"
	local w=$((827 * dpi / 100))
	local h=$((1169 * dpi / 100))
	echo "${w}x${h}"
}

process_images_parallel() {
	local pdf_tmp_dir="$1"
	local dpi="$2"
	local quality="$3"
	local color_mode="$4"
	local page_count="$5"

	local resize_args=()
	if [ "$PAGE_SIZE" = "A4" ]; then
		local geometry
		geometry=$(get_a4_geometry "$dpi")
		[[ -n "$geometry" ]] && resize_args=(-resize "${geometry}>") || resize_args=()
	fi

	local colorspace_args=()
	[[ "$color_mode" = "gray" ]] && colorspace_args=(-colorspace Gray -type Grayscale) || colorspace_args=(-colorspace sRGB -type TrueColor)

	update_progress "Optimizing" 50

	mapfile -t raw_imgs < <(find "$pdf_tmp_dir" -maxdepth 1 -type f -name 'raw-*.png' | sort)
	local processed_pages=0

	for img in "${raw_imgs[@]}"; do
		filename=$(basename "$img")
		local outname="${filename//raw-/opt-}"
		outname="${outname%.*}.${IMG_FORMAT}"

		local pct=$((50 + (processed_pages * 40 / (page_count > 0 ? page_count : 1))))
		draw_progress_bar "Magick: Processing Page: $filename | Completed: $processed_pages/$page_count" "$pct"
		(
			convert "$img" \
				-filter Catrom \
				"${resize_args[@]}" \
				-units PixelsPerInch -density "$dpi" \
				-strip \
				-interlace Plane \
				-sampling-factor 4:4:4 \
				"${colorspace_args[@]}" \
				-quality "$quality" \
				"$pdf_tmp_dir/$outname" >/dev/null 2>&1
			# -unsharp 0x0.5+0.85.0+0.02 \
			# -level 10%,90% \
		) &

		((processed_pages++))

		if [[ $(jobs -rp | wc -l) -ge $THREADS ]]; then
			wait -n
		fi
	done
	wait
}

compress_pdf() {
	local pdf_path_abs="$1"
	local pdf_tmp_dir="$2"
	local dpi="$3"
	local quality="$4"
	local color_mode="$5"
	local page_count="$6"
	local p_name="$7"

	log "info" "Profile: $p_name (DPI: $dpi, Q: $quality)"

	rm -f "$pdf_tmp_dir"/opt-*.${IMG_FORMAT} "$pdf_tmp_dir"/output.pdf

	update_progress "Rasterizing" 0

	local device="png16m"
	[ "$color_mode" = "gray" ] && device="pnggray"

	stdbuf -oL -eL gs -dSAFER -dBATCH -dNOPAUSE \
		-sDEVICE="$device" \
		-r"$dpi" \
		-dTextAlphaBits=4 \
		-dGraphicsAlphaBits=4 \
		-sOutputFile="$pdf_tmp_dir/raw-%04d.png" \
		"$pdf_path_abs" 2>&1 | while IFS= read -r line; do
		if [[ $line =~ ^Page[[:space:]]+([0-9]+)$ ]]; then
			page="${BASH_REMATCH[1]}"
			pct=$((page * 40 / page_count))
			draw_progress_bar "GS: Rasterizing Page: $page/$page_count" "$pct"
		fi
	done

	update_progress "Processing" 40

	process_images_parallel "$pdf_tmp_dir" "$dpi" "$quality" "$color_mode" "$page_count"

	update_progress "Building" 90 "img2pdf: Creating PDF"
	mapfile -t imgs < <(find "$pdf_tmp_dir" -name "opt-*.${IMG_FORMAT}" | sort)

	if [ ${#imgs[@]} -eq 0 ]; then
		log "warn" "No images processed"
		return
	fi

	local pagesize_arg=()
	[[ $PAGE_SIZE = 'A4' ]] && pagesize_arg=(--pagesize A4) || pagesize_arg=()
	img2pdf "${imgs[@]}" "${pagesize_arg[@]}" -o "$pdf_tmp_dir/output.pdf" >/dev/null 2>&1

	local size
	size=$(stat -c%s "$pdf_tmp_dir/output.pdf")
	log "info" "Size: $((size / 1024 / 1024)) MB"

	echo "$size"
}

process_pdf() {
	local pdf_path="$1"
	local pdf_path_abs
	pdf_path_abs="$(readlink -f "$pdf_path")"
	local pdf_name
	pdf_name="$(basename "$pdf_path" .pdf)"
	local pdf_original_dir
	pdf_original_dir="$(dirname "$pdf_path_abs")"

	local pdf_tmp_dir="$TMPROOT/$pdf_name"

	mkdir -p "$pdf_tmp_dir"

	log "info" "Optimizing $pdf_name.pdf"

	local pages
	pages=$(pdfinfo "$pdf_path_abs" 2>/dev/null | awk '/^Pages:/ {print $2}' || echo 1)

	log "info" "Pages: $pages | Limit: ${TARGET_MB}MB | Parallel Threads: $THREADS"

	local current_mode="$COLOR_MODE"
	if [ "$COLOR_MODE" = "auto" ]; then
		set +o pipefail
		if pdfimages -list "$pdf_path_abs" 2>/dev/null | grep -qiE 'rgb|cmyk'; then
			current_mode="color"
		else
			current_mode="gray"
		fi
		set -o pipefail
	fi
	log "info" "Color Mode: $current_mode | IMG Format: $([ "$IMG_FORMAT" = 'jpg' ] && echo 'JPEG' || echo 'PNG') | Page Size: $([ "$PAGE_SIZE" = 'A4' ] && echo 'A4' || echo 'default')"

	local success=0
	declare -a profiles

	if [ -n "$CUSTOM_DPI" ] || [ -n "$CUSTOM_QUALITY" ]; then
		local d=${CUSTOM_DPI:-200}
		local q=${CUSTOM_QUALITY:-80}
		profiles=("Custom $d $q")
	else
		profiles=(
			"High 300 80"
			"Medium 250 80"
			"Standard 200 75"
			"Low 180 65"
		)
	fi

	local best_size=9999999999
	local best_file=""

	for profile in "${profiles[@]}"; do
		read -r p_name p_dpi p_qual <<<"$profile"

		local pdf_size_bytes
		pdf_size_bytes=$(compress_pdf "$pdf_path_abs" "$pdf_tmp_dir" "$p_dpi" "$p_qual" "$current_mode" "$pages" "$p_name")

		if ! [[ "$pdf_size_bytes" =~ ^[0-9]+$ ]]; then
			log "warn" "Error in profile $p_name"
			continue
		fi

		if [ "$pdf_size_bytes" -lt "$best_size" ]; then
			best_size=$pdf_size_bytes
			cp "$pdf_tmp_dir/output.pdf" "$pdf_tmp_dir/best.pdf"
			best_file="$pdf_tmp_dir/best.pdf"
		fi

		if [ "$pdf_size_bytes" -le "$TARGET_BYTES" ]; then
			success=1
			log "info" "${GREEN}Target size satisfied ($((pdf_size_bytes / 1024)) KB)${RESET}"
			break
		fi

		log "warn" "Too large, trying next profile..."
	done

	update_progress "Saving" 100
	local output_path="$pdf_original_dir/${pdf_name}-${SUFFIX}.pdf"

	if [ $success -eq 1 ]; then
		cp "$pdf_tmp_dir/output.pdf" "$output_path"
	else
		if [ -f "$best_file" ]; then
			cp "$best_file" "$output_path"
			log "warn" "Target could not be met. Saved smallest: $((best_size / 1048576)) MB"
		else
			log "warn" "Processing failed completely."
		fi
	fi
	rm -rf "$pdf_tmp_dir"
}

tput civis >&2
check_deps
echo "" >&2

for pdf in "$@"; do
	if [ ! -f "$pdf" ]; then
		log "warn" "File missing: $pdf"
		continue
	fi
	process_pdf "$pdf"
done

clean_terminal
log "info" "Finished."
