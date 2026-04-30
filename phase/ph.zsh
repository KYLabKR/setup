#!/bin/bash

set -euo pipefail

# 원래 프로젝트 디렉토리 (setenv.zsh 위치)
SCRIPT_DIR="/Users/gimnamgyeong/knk/1_KYLab/api-specs"

run_phase() {
	if ! command -v phase >/dev/null 2>&1; then
		echo "phase CLI를 찾을 수 없습니다." >&2
		exit 1
	fi

	command phase "$@"
}

handle_secrets_export() {
	if ! command -v phase >/dev/null 2>&1; then
		echo "phase CLI를 찾을 수 없습니다." >&2
		exit 1
	fi

	local format_value=""
	local has_format=0
	local expect_format_value=0
	local arg

	for arg in "$@"; do
		if [[ "$expect_format_value" -eq 1 ]]; then
			format_value="$arg"
			expect_format_value=0
			continue
		fi

		case "$arg" in
			--format)
				has_format=1
				expect_format_value=1
				;;
			--format=*)
				has_format=1
				format_value="${arg#--format=}"
				expect_format_value=0
				;;
		esac
	done

	if [[ "$has_format" -eq 1 && "$format_value" != "dotenv" ]]; then
		command phase secrets export "$@"
		return $?
	fi

	local temp_output temp_result temp_imported
	temp_output=$(mktemp)
	temp_result=$(mktemp)
	temp_imported=$(mktemp)

	# phase secrets export 실행
	command phase secrets export "$@" > "$temp_output"

	# 단계 1: 원본 파일의 변수들을 처리 (플레이스홀더 확인)
	while IFS='' read -r line || [[ -n "$line" ]]; do
		# 빈 줄, 주석, key=value 형식이 아닌 줄은 그대로 유지
		if [[ -z "$line" || "$line" =~ ^# || "$line" != *"="* ]]; then
			echo "$line" >> "$temp_result"
			continue
		fi

		local key value
		key="${line%%=*}"
		value="${line#*=}"

		# 값 전체가 플레이스홀더일 때만 처리
		if [[ "$value" == "\${"* && "$value" == *"}" ]]; then
			# ${app::env} 형식의 플레이스홀더 감지
			if [[ "$value" =~ ^\$\{([^:}]+)::([^.}]+)(\.)?\[^}]*\}$ ]]; then
				local app_name="${BASH_REMATCH[1]}"
				local env_name="${BASH_REMATCH[2]}"

				# 플레이스홀더 대신에 해당 앱/환경의 변수들을 임시파일에 저장
				command phase secrets export --app "$app_name" --env "$env_name" 2>/dev/null >> "$temp_imported"
				continue
			fi

			# ${env} 형식의 플레이스홀더 감지 (app 없음)
			if [[ "$value" =~ ^\$\{([^:}]+)\}$ ]]; then
				local env_name="${BASH_REMATCH[1]}"

				# app 없이 env만으로 요청
				command phase secrets export --env "$env_name" 2>/dev/null >> "$temp_imported"
				continue
			fi
		fi

		# 일반 변수는 원문 그대로 출력
		echo "$line" >> "$temp_result"
	done < "$temp_output"

	# 단계 2: 임포트된 변수들 중에서 중복된 것 제외
	while IFS='=' read -r imported_key imported_value; do
		[[ -z "$imported_key" || "$imported_key" =~ ^# ]] && continue

		# 원본 파일에 이미 있는 변수는 건너뛰기
		if grep -q "^${imported_key}=" "$temp_result" 2>/dev/null; then
			continue
		fi

		# 새로운 변수만 추가
		echo "$imported_key=$imported_value" >> "$temp_result"
	done < "$temp_imported"

	# 결과 출력
	cat "$temp_result"

	rm -f "$temp_output" "$temp_result" "$temp_imported"
}

resolve_sync_block() {
	local input_file="$1"
	local cycle_stack="$2"
	local output_file="$3"

	local tmp_entries
	local tmp_values
	local tmp_seen_keys
	tmp_entries=$(mktemp)
	tmp_values=$(mktemp)
	tmp_seen_keys=$(mktemp)

	: > "$tmp_entries"
	: > "$tmp_values"
	: > "$tmp_seen_keys"
	: > "$output_file"

	while IFS='' read -r line || [[ -n "$line" ]]; do
		if [[ "$line" != *"="* ]]; then
			printf 'RAW\t%s\n' "$line" >> "$tmp_entries"
			continue
		fi

		local key
		local value
		key="${line%%=*}"
		value="${line#*=}"

		local placeholder_processed=0
		if [[ "$value" == "\${"* && "$value" == *"}" ]]; then
			local inner
			local parse_ok=1
			local ref_app=""
			local ref_env=""
			local ref_path="/"
			local rest=""
			local ref_remainder=""

			inner="${value#\$\{}"
			inner="${inner%\}}"

			if [[ -z "$inner" || "$inner" == *[[:space:]]* ]]; then
				parse_ok=0
			fi

			if [[ "$parse_ok" -eq 1 ]]; then
				case "$inner" in
					*"::"*)
						ref_app="${inner%%::*}"
						rest="${inner#*::}"

						if [[ -z "$ref_app" || -z "$rest" || "$rest" == *"::"* ]]; then
							parse_ok=0
						fi
						;;
					*)
						rest="$inner"
						;;
				esac
			fi

			if [[ "$parse_ok" -eq 1 ]]; then
				case "$rest" in
					*/*)
						ref_env="${rest%%/*}"
						ref_remainder="${rest#*/}"

						if [[ -z "$ref_env" || -z "$ref_remainder" ]]; then
							parse_ok=0
						else
							case "$ref_remainder" in
								/*|*/|*//*)
									parse_ok=0
									;;
								*)
									ref_path="/$ref_remainder"
									;;
							esac
						fi
						;;
					*)
						ref_env="$rest"
						ref_path="/"
						;;
				esac
			fi

			if [[ "$parse_ok" -eq 1 && ( -z "$ref_env" || "$ref_env" == *[[:space:]]* ) ]]; then
				parse_ok=0
			fi

			if [[ "$parse_ok" -eq 1 && -n "$ref_app" ]]; then
				if [[ "$ref_app" == *[[:space:]]* || "$ref_app" == */* ]]; then
					parse_ok=0
				fi
			fi

			if [[ "$parse_ok" -eq 1 ]]; then
				local canonical_app="current"
				local canonical_target=""

				if [[ -n "$ref_app" ]]; then
					canonical_app="$ref_app"
				fi

				canonical_target="${canonical_app}::${ref_env}::${ref_path}"

				if grep -F -x -q "$canonical_target" "$cycle_stack"; then
					echo "error: cycle detected: $canonical_target" >&2
					rm -f "$tmp_entries" "$tmp_values" "$tmp_seen_keys"
					return 1
				fi

				printf '%s\n' "$canonical_target" >> "$cycle_stack"

				local tmp_ref_root
				local tmp_ref_overlay
				local tmp_ref_merged
				local tmp_ref_root_keys
				local tmp_ref_root_values
				local tmp_ref_overlay_keys
				local tmp_ref_overlay_values
				local tmp_ref_emitted_keys
				local tmp_ref_work
				local tmp_ref_resolved
				tmp_ref_root=$(mktemp)
				tmp_ref_overlay=$(mktemp)
				tmp_ref_merged=$(mktemp)
				tmp_ref_root_keys=$(mktemp)
				tmp_ref_root_values=$(mktemp)
				tmp_ref_overlay_keys=$(mktemp)
				tmp_ref_overlay_values=$(mktemp)
				tmp_ref_emitted_keys=$(mktemp)
				tmp_ref_resolved=$(mktemp)

				local root_export_ok=1
				if [[ -n "$ref_app" ]]; then
					if ! command phase secrets export --app "$ref_app" --env "$ref_env" --path "/" > "$tmp_ref_root"; then
						root_export_ok=0
					fi
				else
					if ! command phase secrets export --env "$ref_env" --path "/" > "$tmp_ref_root"; then
						root_export_ok=0
					fi
				fi

				if [[ "$root_export_ok" -eq 1 ]]; then
					if [[ "$ref_path" == "/" ]]; then
						cat "$tmp_ref_root" > "$tmp_ref_merged"
					else
						local overlay_export_ok=1
						if [[ -n "$ref_app" ]]; then
							if ! command phase secrets export --app "$ref_app" --env "$ref_env" --path "$ref_path" > "$tmp_ref_overlay"; then
								overlay_export_ok=0
							fi
						else
							if ! command phase secrets export --env "$ref_env" --path "$ref_path" > "$tmp_ref_overlay"; then
								overlay_export_ok=0
							fi
						fi

						if [[ "$overlay_export_ok" -eq 0 || ! -s "$tmp_ref_overlay" ]]; then
							: # explicit path export failed or empty → preserve original placeholder line (leave tmp_ref_merged empty)
						else
							: > "$tmp_ref_merged"
							: > "$tmp_ref_root_keys"
							: > "$tmp_ref_root_values"
							: > "$tmp_ref_overlay_keys"
							: > "$tmp_ref_overlay_values"
							: > "$tmp_ref_emitted_keys"

							while IFS='' read -r root_line || [[ -n "$root_line" ]]; do
								if [[ "$root_line" != *"="* ]]; then
									continue
								fi

								local root_key
								local root_value
								root_key="${root_line%%=*}"
								root_value="${root_line#*=}"

								if ! grep -F -x -q "$root_key" "$tmp_ref_root_keys"; then
									printf '%s\n' "$root_key" >> "$tmp_ref_root_keys"
									printf '%s\t%s\n' "$root_key" "$root_value" >> "$tmp_ref_root_values"
								fi
							done < "$tmp_ref_root"

							while IFS='' read -r overlay_line || [[ -n "$overlay_line" ]]; do
								if [[ "$overlay_line" != *"="* ]]; then
									continue
								fi

								local overlay_key
								local overlay_value
								overlay_key="${overlay_line%%=*}"
								overlay_value="${overlay_line#*=}"

								if grep -F -x -q "$overlay_key" "$tmp_ref_root_keys"; then
									tmp_ref_work=$(mktemp)
									while IFS='' read -r kv_line || [[ -n "$kv_line" ]]; do
										local kv_key
										kv_key="${kv_line%%$'\t'*}"

										if [[ "$kv_key" == "$overlay_key" ]]; then
											printf '%s\t%s\n' "$kv_key" "$overlay_value" >> "$tmp_ref_work"
										else
											printf '%s\n' "$kv_line" >> "$tmp_ref_work"
										fi
									done < "$tmp_ref_root_values"
									mv "$tmp_ref_work" "$tmp_ref_root_values"
								else
									if grep -F -x -q "$overlay_key" "$tmp_ref_overlay_keys"; then
										tmp_ref_work=$(mktemp)
										while IFS='' read -r kv_line || [[ -n "$kv_line" ]]; do
											local kv_key
											kv_key="${kv_line%%$'\t'*}"

											if [[ "$kv_key" == "$overlay_key" ]]; then
												printf '%s\t%s\n' "$kv_key" "$overlay_value" >> "$tmp_ref_work"
											else
												printf '%s\n' "$kv_line" >> "$tmp_ref_work"
											fi
										done < "$tmp_ref_overlay_values"
										mv "$tmp_ref_work" "$tmp_ref_overlay_values"
									else
										printf '%s\n' "$overlay_key" >> "$tmp_ref_overlay_keys"
										printf '%s\t%s\n' "$overlay_key" "$overlay_value" >> "$tmp_ref_overlay_values"
									fi
								fi
							done < "$tmp_ref_overlay"

							while IFS='' read -r root_line || [[ -n "$root_line" ]]; do
								if [[ "$root_line" != *"="* ]]; then
									printf '%s\n' "$root_line" >> "$tmp_ref_merged"
									continue
								fi

								local root_key
								root_key="${root_line%%=*}"

								if grep -F -x -q "$root_key" "$tmp_ref_emitted_keys"; then
									continue
								fi

								local selected_value=""
								local found_value=0
								while IFS='' read -r kv_line || [[ -n "$kv_line" ]]; do
									local kv_key
									kv_key="${kv_line%%$'\t'*}"

									if [[ "$kv_key" == "$root_key" ]]; then
										selected_value="${kv_line#*$'\t'}"
										found_value=1
										break
									fi
								done < "$tmp_ref_root_values"

								if [[ "$found_value" -eq 1 ]]; then
									printf '%s=%s\n' "$root_key" "$selected_value" >> "$tmp_ref_merged"
									printf '%s\n' "$root_key" >> "$tmp_ref_emitted_keys"
								else
									printf '%s\n' "$root_line" >> "$tmp_ref_merged"
								fi
							done < "$tmp_ref_root"

							while IFS='' read -r overlay_key || [[ -n "$overlay_key" ]]; do
								if [[ -z "$overlay_key" ]]; then
									continue
								fi

								local selected_value=""
								local found_value=0
								while IFS='' read -r kv_line || [[ -n "$kv_line" ]]; do
									local kv_key
									kv_key="${kv_line%%$'\t'*}"

									if [[ "$kv_key" == "$overlay_key" ]]; then
										selected_value="${kv_line#*$'\t'}"
										found_value=1
										break
									fi
								done < "$tmp_ref_overlay_values"

								if [[ "$found_value" -eq 1 ]]; then
									printf '%s=%s\n' "$overlay_key" "$selected_value" >> "$tmp_ref_merged"
								fi
							done < "$tmp_ref_overlay_keys"
						fi
					fi

					if [[ -s "$tmp_ref_merged" ]]; then
						if ! resolve_sync_block "$tmp_ref_merged" "$cycle_stack" "$tmp_ref_resolved"; then
							local tmp_pop
							tmp_pop=$(mktemp)
							if [[ -s "$cycle_stack" ]]; then
								sed '$d' "$cycle_stack" > "$tmp_pop"
								mv "$tmp_pop" "$cycle_stack"
							else
								rm -f "$tmp_pop"
							fi

							rm -f "$tmp_ref_root" "$tmp_ref_overlay" "$tmp_ref_merged" "$tmp_ref_root_keys" "$tmp_ref_root_values" "$tmp_ref_overlay_keys" "$tmp_ref_overlay_values" "$tmp_ref_emitted_keys" "$tmp_ref_resolved"
							rm -f "$tmp_entries" "$tmp_values" "$tmp_seen_keys"
							return 1
						fi

						if [[ -s "$tmp_ref_resolved" ]]; then
							while IFS='' read -r resolved_line || [[ -n "$resolved_line" ]]; do
								if [[ "$resolved_line" != *"="* ]]; then
									printf 'RAW\t%s\n' "$resolved_line" >> "$tmp_entries"
									continue
								fi

								local resolved_key
								local resolved_value
								resolved_key="${resolved_line%%=*}"
								resolved_value="${resolved_line#*=}"

								if grep -F -x -q "$resolved_key" "$tmp_seen_keys"; then
									tmp_ref_work=$(mktemp)
									while IFS='' read -r kv_line || [[ -n "$kv_line" ]]; do
										local kv_key
										kv_key="${kv_line%%$'\t'*}"

										if [[ "$kv_key" == "$resolved_key" ]]; then
											printf '%s\t%s\n' "$kv_key" "$resolved_value" >> "$tmp_ref_work"
										else
											printf '%s\n' "$kv_line" >> "$tmp_ref_work"
										fi
									done < "$tmp_values"
									mv "$tmp_ref_work" "$tmp_values"
								else
									printf '%s\n' "$resolved_key" >> "$tmp_seen_keys"
									printf 'KEY\t%s\n' "$resolved_key" >> "$tmp_entries"
									printf '%s\t%s\n' "$resolved_key" "$resolved_value" >> "$tmp_values"
								fi
							done < "$tmp_ref_resolved"

							placeholder_processed=1
						fi
					fi
				fi

				local tmp_pop
				tmp_pop=$(mktemp)
				if [[ -s "$cycle_stack" ]]; then
					sed '$d' "$cycle_stack" > "$tmp_pop"
					mv "$tmp_pop" "$cycle_stack"
				else
					rm -f "$tmp_pop"
				fi

				rm -f "$tmp_ref_root" "$tmp_ref_overlay" "$tmp_ref_merged" "$tmp_ref_root_keys" "$tmp_ref_root_values" "$tmp_ref_overlay_keys" "$tmp_ref_overlay_values" "$tmp_ref_emitted_keys" "$tmp_ref_resolved"

				if [[ "$placeholder_processed" -eq 1 ]]; then
					continue
				fi
			fi
		fi

		if grep -F -x -q "$key" "$tmp_seen_keys"; then
			local tmp_work
			tmp_work=$(mktemp)
			while IFS='' read -r kv_line || [[ -n "$kv_line" ]]; do
				local kv_key
				kv_key="${kv_line%%$'\t'*}"

				if [[ "$kv_key" == "$key" ]]; then
					printf '%s\t%s\n' "$kv_key" "$value" >> "$tmp_work"
				else
					printf '%s\n' "$kv_line" >> "$tmp_work"
				fi
			done < "$tmp_values"
			mv "$tmp_work" "$tmp_values"
		else
			printf '%s\n' "$key" >> "$tmp_seen_keys"
			printf 'KEY\t%s\n' "$key" >> "$tmp_entries"
			printf '%s\t%s\n' "$key" "$value" >> "$tmp_values"
		fi
	done < "$input_file"

	: > "$output_file"
	while IFS='' read -r entry_line || [[ -n "$entry_line" ]]; do
		local entry_type
		local entry_value
		entry_type="${entry_line%%$'\t'*}"
		entry_value="${entry_line#*$'\t'}"

		if [[ "$entry_type" == "RAW" ]]; then
			printf '%s\n' "$entry_value" >> "$output_file"
			continue
		fi

		if [[ "$entry_type" == "KEY" ]]; then
			local selected_value=""
			local found_value=0
			while IFS='' read -r kv_line || [[ -n "$kv_line" ]]; do
				local kv_key
				kv_key="${kv_line%%$'\t'*}"

				if [[ "$kv_key" == "$entry_value" ]]; then
					selected_value="${kv_line#*$'\t'}"
					found_value=1
					break
				fi
			done < "$tmp_values"

			if [[ "$found_value" -eq 1 ]]; then
				printf '%s=%s\n' "$entry_value" "$selected_value" >> "$output_file"
			fi
		fi
	done < "$tmp_entries"

	rm -f "$tmp_entries" "$tmp_values" "$tmp_seen_keys"
}

run_custom_command() {
	local command_name="$1"
	shift || true

	case "$command_name" in
		setenv|sync-env)
			"$SCRIPT_DIR/setenv.zsh" "$@"
			;;
		sync)
			if [[ $# -ne 1 ]]; then
				echo "usage: ph sync ENV[/path...]" >&2
				exit 1
			fi

			local target="$1"
			local sync_env
			local sync_remainder=""
			local sync_path=""

			case "$target" in
				*"::"*)
					echo "usage: ph sync ENV[/path...]" >&2
					exit 1
					;;
			esac

			case "$target" in
				-*)
					echo "usage: ph sync ENV[/path...]" >&2
					exit 1
					;;
			esac

			case "$target" in
				*/*)
					sync_env="${target%%/*}"
					sync_remainder="${target#*/}"

					if [[ -z "$sync_env" || -z "$sync_remainder" ]]; then
						echo "usage: ph sync ENV[/path...]" >&2
						exit 1
					fi

					case "$sync_remainder" in
						/*|*/|*//*)
							echo "usage: ph sync ENV[/path...]" >&2
							exit 1
							;;
					esac

					sync_path="/$sync_remainder"
					;;
				*)
					sync_env="$target"
					if [[ -z "$sync_env" ]]; then
						echo "usage: ph sync ENV[/path...]" >&2
						exit 1
					fi
					;;
			esac

			local merge_result
			local tmp_root
			local tmp_overlay
			local tmp_root_keys
			local tmp_root_values
			local tmp_overlay_keys
			local tmp_overlay_values
			local tmp_emitted_keys
			local tmp_work
			local tmp_cycle_stack
			local tmp_resolved

			merge_result=$(mktemp)
			tmp_root=$(mktemp)
			tmp_overlay=$(mktemp)
			tmp_root_keys=$(mktemp)
			tmp_root_values=$(mktemp)
			tmp_overlay_keys=$(mktemp)
			tmp_overlay_values=$(mktemp)
			tmp_emitted_keys=$(mktemp)
			tmp_cycle_stack=$(mktemp)
			tmp_resolved=$(mktemp)

			if command phase secrets export --env "$sync_env" --path "/" > "$tmp_root"; then
				:
			else
				local root_status=$?
				rm -f "$merge_result" "$tmp_root" "$tmp_overlay" "$tmp_root_keys" "$tmp_root_values" "$tmp_overlay_keys" "$tmp_overlay_values" "$tmp_emitted_keys" "$tmp_cycle_stack" "$tmp_resolved"
				return "$root_status"
			fi

			if [[ -z "$sync_path" ]]; then
				cat "$tmp_root" > "$merge_result"
				: > "$tmp_cycle_stack"
				if ! resolve_sync_block "$merge_result" "$tmp_cycle_stack" "$tmp_resolved"; then
					rm -f "$merge_result" "$tmp_root" "$tmp_overlay" "$tmp_root_keys" "$tmp_root_values" "$tmp_overlay_keys" "$tmp_overlay_values" "$tmp_emitted_keys" "$tmp_cycle_stack" "$tmp_resolved"
					return 1
				fi
				local tmp_dotenv
				tmp_dotenv=".env.ph-sync.$$"
				if ! cat "$tmp_resolved" > "$tmp_dotenv"; then
					rm -f "$tmp_dotenv"
					rm -f "$merge_result" "$tmp_root" "$tmp_overlay" "$tmp_root_keys" "$tmp_root_values" "$tmp_overlay_keys" "$tmp_overlay_values" "$tmp_emitted_keys" "$tmp_cycle_stack" "$tmp_resolved"
					return 1
				fi
				if ! mv "$tmp_dotenv" .env; then
					rm -f "$tmp_dotenv"
					rm -f "$merge_result" "$tmp_root" "$tmp_overlay" "$tmp_root_keys" "$tmp_root_values" "$tmp_overlay_keys" "$tmp_overlay_values" "$tmp_emitted_keys" "$tmp_cycle_stack" "$tmp_resolved"
					return 1
				fi
				rm -f "$merge_result" "$tmp_root" "$tmp_overlay" "$tmp_root_keys" "$tmp_root_values" "$tmp_overlay_keys" "$tmp_overlay_values" "$tmp_emitted_keys" "$tmp_cycle_stack" "$tmp_resolved"
				return 0
			fi

			if command phase secrets export --env "$sync_env" --path "$sync_path" > "$tmp_overlay"; then
				:
			else
				local overlay_status=$?
				rm -f "$merge_result" "$tmp_root" "$tmp_overlay" "$tmp_root_keys" "$tmp_root_values" "$tmp_overlay_keys" "$tmp_overlay_values" "$tmp_emitted_keys" "$tmp_cycle_stack" "$tmp_resolved"
				return "$overlay_status"
			fi

			if [[ ! -s "$tmp_overlay" ]]; then
				cat "$tmp_root" > "$merge_result"
				: > "$tmp_cycle_stack"
				if ! resolve_sync_block "$merge_result" "$tmp_cycle_stack" "$tmp_resolved"; then
					rm -f "$merge_result" "$tmp_root" "$tmp_overlay" "$tmp_root_keys" "$tmp_root_values" "$tmp_overlay_keys" "$tmp_overlay_values" "$tmp_emitted_keys" "$tmp_cycle_stack" "$tmp_resolved"
					return 1
				fi
				local tmp_dotenv
				tmp_dotenv=".env.ph-sync.$$"
				if ! cat "$tmp_resolved" > "$tmp_dotenv"; then
					rm -f "$tmp_dotenv"
					rm -f "$merge_result" "$tmp_root" "$tmp_overlay" "$tmp_root_keys" "$tmp_root_values" "$tmp_overlay_keys" "$tmp_overlay_values" "$tmp_emitted_keys" "$tmp_cycle_stack" "$tmp_resolved"
					return 1
				fi
				if ! mv "$tmp_dotenv" .env; then
					rm -f "$tmp_dotenv"
					rm -f "$merge_result" "$tmp_root" "$tmp_overlay" "$tmp_root_keys" "$tmp_root_values" "$tmp_overlay_keys" "$tmp_overlay_values" "$tmp_emitted_keys" "$tmp_cycle_stack" "$tmp_resolved"
					return 1
				fi
				rm -f "$merge_result" "$tmp_root" "$tmp_overlay" "$tmp_root_keys" "$tmp_root_values" "$tmp_overlay_keys" "$tmp_overlay_values" "$tmp_emitted_keys" "$tmp_cycle_stack" "$tmp_resolved"
				return 0
			fi

			: > "$merge_result"
			: > "$tmp_root_keys"
			: > "$tmp_root_values"
			: > "$tmp_overlay_keys"
			: > "$tmp_overlay_values"
			: > "$tmp_emitted_keys"

			while IFS='' read -r root_line || [[ -n "$root_line" ]]; do
				if [[ "$root_line" != *"="* ]]; then
					continue
				fi

				local root_key
				local root_value
				root_key="${root_line%%=*}"
				root_value="${root_line#*=}"

				if ! grep -F -x -q "$root_key" "$tmp_root_keys"; then
					printf '%s\n' "$root_key" >> "$tmp_root_keys"
					printf '%s\t%s\n' "$root_key" "$root_value" >> "$tmp_root_values"
				fi
			done < "$tmp_root"

			while IFS='' read -r overlay_line || [[ -n "$overlay_line" ]]; do
				if [[ "$overlay_line" != *"="* ]]; then
					continue
				fi

				local overlay_key
				local overlay_value
				overlay_key="${overlay_line%%=*}"
				overlay_value="${overlay_line#*=}"

				if grep -F -x -q "$overlay_key" "$tmp_root_keys"; then
					tmp_work=$(mktemp)
					while IFS='' read -r kv_line || [[ -n "$kv_line" ]]; do
						local kv_key
						kv_key="${kv_line%%$'\t'*}"

						if [[ "$kv_key" == "$overlay_key" ]]; then
							printf '%s\t%s\n' "$kv_key" "$overlay_value" >> "$tmp_work"
						else
							printf '%s\n' "$kv_line" >> "$tmp_work"
						fi
					done < "$tmp_root_values"
					mv "$tmp_work" "$tmp_root_values"
				else
					if grep -F -x -q "$overlay_key" "$tmp_overlay_keys"; then
						tmp_work=$(mktemp)
						while IFS='' read -r kv_line || [[ -n "$kv_line" ]]; do
							local kv_key
							kv_key="${kv_line%%$'\t'*}"

							if [[ "$kv_key" == "$overlay_key" ]]; then
								printf '%s\t%s\n' "$kv_key" "$overlay_value" >> "$tmp_work"
							else
								printf '%s\n' "$kv_line" >> "$tmp_work"
							fi
						done < "$tmp_overlay_values"
						mv "$tmp_work" "$tmp_overlay_values"
					else
						printf '%s\n' "$overlay_key" >> "$tmp_overlay_keys"
						printf '%s\t%s\n' "$overlay_key" "$overlay_value" >> "$tmp_overlay_values"
					fi
				fi
			done < "$tmp_overlay"

			while IFS='' read -r root_line || [[ -n "$root_line" ]]; do
				if [[ "$root_line" != *"="* ]]; then
					printf '%s\n' "$root_line" >> "$merge_result"
					continue
				fi

				local root_key
				root_key="${root_line%%=*}"

				if grep -F -x -q "$root_key" "$tmp_emitted_keys"; then
					continue
				fi

				local selected_value=""
				local found_value=0
				while IFS='' read -r kv_line || [[ -n "$kv_line" ]]; do
					local kv_key
					kv_key="${kv_line%%$'\t'*}"

					if [[ "$kv_key" == "$root_key" ]]; then
						selected_value="${kv_line#*$'\t'}"
						found_value=1
						break
					fi
				done < "$tmp_root_values"

				if [[ "$found_value" -eq 1 ]]; then
					printf '%s=%s\n' "$root_key" "$selected_value" >> "$merge_result"
					printf '%s\n' "$root_key" >> "$tmp_emitted_keys"
				else
					printf '%s\n' "$root_line" >> "$merge_result"
				fi
			done < "$tmp_root"

			while IFS='' read -r overlay_key || [[ -n "$overlay_key" ]]; do
				if [[ -z "$overlay_key" ]]; then
					continue
				fi

				local selected_value=""
				local found_value=0
				while IFS='' read -r kv_line || [[ -n "$kv_line" ]]; do
					local kv_key
					kv_key="${kv_line%%$'\t'*}"

					if [[ "$kv_key" == "$overlay_key" ]]; then
						selected_value="${kv_line#*$'\t'}"
						found_value=1
						break
					fi
				done < "$tmp_overlay_values"

				if [[ "$found_value" -eq 1 ]]; then
					printf '%s=%s\n' "$overlay_key" "$selected_value" >> "$merge_result"
				fi
			done < "$tmp_overlay_keys"

			: > "$tmp_cycle_stack"
			if ! resolve_sync_block "$merge_result" "$tmp_cycle_stack" "$tmp_resolved"; then
				rm -f "$merge_result" "$tmp_root" "$tmp_overlay" "$tmp_root_keys" "$tmp_root_values" "$tmp_overlay_keys" "$tmp_overlay_values" "$tmp_emitted_keys" "$tmp_cycle_stack" "$tmp_resolved"
				return 1
			fi

			local tmp_dotenv
			tmp_dotenv=".env.ph-sync.$$"
			if ! cat "$tmp_resolved" > "$tmp_dotenv"; then
				rm -f "$tmp_dotenv"
				rm -f "$merge_result" "$tmp_root" "$tmp_overlay" "$tmp_root_keys" "$tmp_root_values" "$tmp_overlay_keys" "$tmp_overlay_values" "$tmp_emitted_keys" "$tmp_cycle_stack" "$tmp_resolved"
				return 1
			fi
			if ! mv "$tmp_dotenv" .env; then
				rm -f "$tmp_dotenv"
				rm -f "$merge_result" "$tmp_root" "$tmp_overlay" "$tmp_root_keys" "$tmp_root_values" "$tmp_overlay_keys" "$tmp_overlay_values" "$tmp_emitted_keys" "$tmp_cycle_stack" "$tmp_resolved"
				return 1
			fi
			rm -f "$merge_result" "$tmp_root" "$tmp_overlay" "$tmp_root_keys" "$tmp_root_values" "$tmp_overlay_keys" "$tmp_overlay_values" "$tmp_emitted_keys" "$tmp_cycle_stack" "$tmp_resolved"
			;;
		secrets)
			if [[ "${1:-}" == "export" ]]; then
				shift
				handle_secrets_export "$@"
			else
				run_phase "secrets" "$@"
			fi
			;;
		*)
			run_phase "$command_name" "$@"
			;;
	esac
}

if [[ $# -eq 0 ]]; then
	cat << 'EOF'

--- ph CLI help ---


  $$\   $$\ $$\     $$\ $$\                $$\       
  $$ | $$  |\$$\   $$  |$$ |               $$ |      
  $$ |$$  /  \$$\ $$  / $$ |      $$$$$$\  $$$$$$$\  
  $$$$$  /    \$$$$  /  $$ |      \____$$\ $$  __$$\ 
  $$  $$<      \$$  /   $$ |      $$$$$$$ |$$ |  $$ |
  $$ |\$$\      $$ |    $$ |     $$  __$$ |$$ |  $$ |
  $$ | \$$\     $$ |    $$$$$$$$\\$$$$$$$ |$$$$$$$  |
  \__|  \__|    \__|    \________|\_______|\_______/ 


Usage: ph <command> [args]

Custom commands:
  sync ENV[/path]     지정된 경로의 환경변수를 .env로 출력
  setenv              setenv.zsh 실행 (SCRIPT_DIR 기준)
  sync-env            sync-env.zsh 실행 (SCRIPT_DIR 기준)
  secrets export      dotenv 포맷으로 secrets export (placeholder 해석 포함)

--- phase CLI help ---
EOF
	run_phase
	exit 0
fi

run_custom_command "$@"
