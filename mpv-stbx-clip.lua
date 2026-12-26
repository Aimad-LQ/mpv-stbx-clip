-- =========================================================================
-- MPV-STBX-CLIP (FFmpeg Accelerated Mode)
-- Ultra-fast media cutting & cropping using FFmpeg & NVENC/CPU acceleration
-- Supports instant stream copy, frame-accurate re-encoding, and online streams
-- =========================================================================

local mp = require("mp")
local utils = require("mp.utils")
local options = require("mp.options")

-- Default configuration options (overridden by mpv-stbx-clip.conf)
local opts = {
    ffmpeg_path = "ffmpeg",
    ytdlp_path = "yt-dlp",
    fast_copy = true,
    copy_subtitles = false,
    encoder = "gpu", -- "gpu" (h264_nvenc) or "cpu" (libx264)
    video_encoder = "", -- Backwards-compatibility fallback
    encoder_preset = "p4", -- GPU: p1-p7 (default p4) | CPU: ultrafast..slow (default fast)
    nvenc_preset = "", -- Backwards-compatibility fallback
    download_path = "~/Downloads",
    out_format_video = "mp4", -- "mp4", "mkv", "mov", or "auto"
    out_format_audio = "m4a", -- "m4a", "mp3", "flac", "wav", "opus"
    out_format_crop = "", -- Backwards-compatibility fallback
    save_in_subfolder = "no", -- "yes", "no", or "smart" (subfolder only for multi-clip batch)
    subfolder_name = "Cuts",
}

options.read_options(opts, "mpv-stbx-clip")

local current_crop_ratio = 0
local current_crop_dims = nil
local orig_chapters = nil
local showing_external = false
local last_cut_path = nil

-- Task queue to serialize re-encoding jobs and prevent GPU/VRAM overload
local job_queue = {}
local is_processing_queue = false

local function process_next_job()
    if #job_queue == 0 then
        is_processing_queue = false
        return
    end
    is_processing_queue = true
    local current_job = table.remove(job_queue, 1)
    current_job(function()
        process_next_job()
    end)
end

local function enqueue_job(job_fn)
    table.insert(job_queue, job_fn)
    if not is_processing_queue then
        process_next_job()
    end
end

-- Locate ffmpeg executable
local function get_ffmpeg_binary()
    if opts.ffmpeg_path and opts.ffmpeg_path ~= "" then
        return opts.ffmpeg_path
    end
    return "ffmpeg"
end

-- Check if path represents an online or network stream
local function is_remote_url(path)
    if not path then
        return false
    end
    return path:find("^https?://") ~= nil or path:find("^ytdl://") ~= nil
end

-- Check if URL requires yt-dlp resolution
local function needs_ytdlp(url)
    if not url then
        return false
    end
    if url:find("^ytdl://") then
        return true
    end
    if url:find("127%.0%.0%.1") or url:find("localhost") then
        return false
    end
    if url:match("%.m3u8[%?#]?") or url:match("%.ts[%?#]?") or url:match("%.mp4[%?#]?") or url:match("%.mkv[%?#]?") then
        return false
    end
    return true
end

-- Format seconds into readable timestamp
local function format_time(seconds)
    if not seconds or seconds < 0 then
        return "00:00"
    end
    local h = math.floor(seconds / 3600)
    local m = math.floor((seconds % 3600) / 60)
    local s = seconds % 60
    if h > 0 then
        return string.format("%02d:%02d:%05.2f", h, m, s)
    else
        return string.format("%02d:%05.2f", m, s)
    end
end

-- Ensure target directory exists (uses fast cmd on Windows, mkdir -p on POSIX)
local is_win_os = os.getenv("windir") ~= nil or os.getenv("WINDIR") ~= nil

local function ensure_dir_exists(dir_path)
    if not dir_path or dir_path == "" then
        return
    end
    if utils.readdir(dir_path) == nil then
        local args
        if is_win_os then
            local win_dir = dir_path:gsub("/", "\\"):gsub("\\+$", "")
            args = { "cmd", "/c", "mkdir", win_dir }
        else
            args = { "mkdir", "-p", dir_path }
        end
        mp.command_native({ name = "subprocess", playback_only = false, args = args })
    end
end

-- Reveal target file in Windows Explorer or system file manager
local function reveal_file(path)
    if not path or path == "" then
        return
    end
    if is_win_os then
        local win_path = path:gsub("/", "\\")
        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            args = { "explorer.exe", "/select,", win_path },
        })
    else
        local dir = utils.split_path(path)
        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            args = { "xdg-open", dir or path },
        })
    end
end

-- Filter out empty or 'Intro' chapters at the start (<= 0.1s)
local function get_filtered_chapters(chaps)
    local res = {}
    for _, c in ipairs(chaps) do
        local t = c.title or ""
        if not (c.time <= 0.1 and (t == " " or t == "" or t == "Intro")) then
            table.insert(res, c)
        end
    end
    return res
end

-- Convert numerical aspect ratios into readable strings
local function get_ratio_string(ratio)
    if current_crop_dims then
        return current_crop_dims.w .. "x" .. current_crop_dims.h
    end
    if not ratio or ratio <= 0 then
        return ""
    end
    if math.abs(ratio - (16 / 9)) < 0.01 then
        return "16_9"
    end
    if math.abs(ratio - (9 / 16)) < 0.01 then
        return "9_16"
    end
    if math.abs(ratio - (4 / 3)) < 0.01 then
        return "4_3"
    end
    if math.abs(ratio - (3 / 4)) < 0.01 then
        return "3_4"
    end
    if math.abs(ratio - 2.40) < 0.01 then
        return "2_40_1"
    end
    return string.format("%.2f", ratio):gsub("%.", "_")
end

-- Resolve video and audio encoder parameters cleanly
local function resolve_encoders(out_ext)
    local enc = opts.encoder
    if not enc or enc == "" then
        enc = opts.video_encoder or "gpu"
    end
    enc = enc:lower():gsub("^%s+", ""):gsub("%s+$", "")

    local v_encoder = "h264_nvenc"
    local is_gpu = true

    if enc == "cpu" or enc == "x264" or enc == "libx264" or enc == "264" then
        v_encoder = "libx264"
        is_gpu = false
    elseif enc == "x265" or enc == "libx265" or enc == "h265" or enc == "265" then
        v_encoder = "libx265"
        is_gpu = false
    elseif enc == "hevc_nvenc" or enc == "h265_nvenc" then
        v_encoder = "hevc_nvenc"
        is_gpu = true
    elseif enc == "qsv" or enc == "h264_qsv" then
        v_encoder = "h264_qsv"
        is_gpu = true
    elseif enc == "amf" or enc == "h264_amf" then
        v_encoder = "h264_amf"
        is_gpu = true
    elseif enc == "gpu" or enc == "nvenc" or enc == "h264_nvenc" then
        v_encoder = "h264_nvenc"
        is_gpu = true
    elseif enc ~= "" and enc ~= "auto" then
        v_encoder = enc
        is_gpu = (enc:find("nvenc") ~= nil or enc:find("qsv") ~= nil or enc:find("amf") ~= nil)
    else
        local v_ext = out_ext:lower()
        if v_ext == "webm" then
            v_encoder = "libvpx-vp9"
            is_gpu = false
        elseif v_ext == "gif" then
            v_encoder = "gif"
            is_gpu = false
        else
            v_encoder = "h264_nvenc"
            is_gpu = true
        end
    end

    local preset = opts.encoder_preset
    if not preset or preset == "" then
        preset = opts.nvenc_preset or ""
    end

    if is_gpu and v_encoder:find("nvenc") then
        if
            preset == ""
            or not (
                preset:match("^p%d")
                or preset:match("^hq")
                or preset:match("^fast")
                or preset:match("^slow")
                or preset:match("^default")
            )
        then
            preset = "p4"
        end
    elseif not is_gpu and (v_encoder == "libx264" or v_encoder == "libx265") then
        if preset == "" or preset:match("^p%d") then
            preset = "fast"
        end
    end

    local a_encoder = "aac"
    local a_ext = out_ext:lower()
    if a_ext == "wav" then
        a_encoder = "pcm_s16le"
    elseif a_ext == "flac" then
        a_encoder = "flac"
    elseif a_ext == "mp3" then
        a_encoder = "libmp3lame"
    elseif a_ext == "opus" or a_ext == "ogg" then
        a_encoder = "opus"
    else
        a_encoder = "aac"
    end

    return v_encoder, preset, is_gpu, a_encoder
end

-- Set start or end loop points for manual cut with duration preview
local function set_mark(mark_type)
    local pos = mp.get_property_number("time-pos")
    if not pos then
        return
    end

    if mark_type == "START" then
        mp.set_property_number("ab-loop-a", pos)
        local b_pos = mp.get_property_number("ab-loop-b")
        if b_pos and b_pos > pos then
            local dur = b_pos - pos
            mp.osd_message(string.format("Mark A [ %s (Duration: %.2fs)", format_time(pos), dur), 2.5)
        else
            mp.osd_message("Mark A [ " .. format_time(pos), 2)
        end
    else
        mp.set_property_number("ab-loop-b", pos)
        local a_pos = mp.get_property_number("ab-loop-a")
        if a_pos then
            local dur = pos - a_pos
            if dur > 0 then
                mp.osd_message(string.format("Mark B ] %s (Duration: %.2fs)", format_time(pos), dur), 2.5)
            else
                mp.osd_message(string.format("Mark B ] %s (Warning: B <= A)", format_time(pos)), 3)
            end
        else
            mp.osd_message("Mark B ] " .. format_time(pos), 2)
        end
    end
end

-- Jump playhead directly to Mark A or Mark B
local function jump_to_mark(which)
    local prop = (which == "START") and "ab-loop-a" or "ab-loop-b"
    local pos = mp.get_property_number(prop)
    if pos then
        mp.commandv("seek", pos, "absolute", "exact")
        mp.osd_message(string.format("Jump to %s [%s]", (which == "START" and "Start" or "End"), format_time(pos)), 2)
    else
        mp.osd_message((which == "START" and "Start Mark [ not set" or "End Mark ] not set"), 2)
    end
end

-- Clear current A-B loop marks
local function clear_marks()
    mp.set_property("ab-loop-a", "no")
    mp.set_property("ab-loop-b", "no")
    mp.osd_message("Marks Cleared", 2)
end

-- Parse chapter titles for Start/End or S/E pairs (e.g. Bastion_V1_Start / Bastion_V1_End, S/E)
local function parse_mark_title(title)
    if not title or title == "" then
        return nil, nil
    end
    local t = title:gsub("^%s+", ""):gsub("%s+$", "")

    -- Suffixes: _Start, -Start,  Start, _End, -End,  End, _S, -S,  S, _E, -E,  E
    local base, tag = t:match("^(.-)[%s_%-]+([Ss][Tt][Aa][Rr][Tt])$")
    if not base then
        base, tag = t:match("^(.-)[%s_%-]+([Ee][Nn][Dd])$")
    end
    if not base then
        base, tag = t:match("^(.-)[%s_%-]+([Ss])$")
    end
    if not base then
        base, tag = t:match("^(.-)[%s_%-]+([Ee])$")
    end

    if base and tag then
        local is_start = (tag:upper() == "START" or tag:upper() == "S")
        return base, (is_start and "START" or "END")
    end

    -- Exact standalone S/E or Start/End
    local upper = t:upper()
    if upper == "S" or upper == "START" then
        return "Clip", "START"
    end
    if upper == "E" or upper == "END" then
        return "Clip", "END"
    end

    return nil, nil
end

-- Extract matched Start/End pairs by name from a list of chapters
local function extract_chapter_pairs(chapters)
    local starts = {}
    local pairs = {}

    for _, ch in ipairs(chapters) do
        local base_name, mark_type = parse_mark_title(ch.title)
        if mark_type == "START" then
            table.insert(starts, { name = base_name, time = ch.time })
        elseif mark_type == "END" then
            local matched_idx = nil
            -- Search for matching base name in reverse
            for i = #starts, 1, -1 do
                if starts[i].name == base_name then
                    matched_idx = i
                    break
                end
            end
            -- Fallback: take last open start if not matched
            if not matched_idx and #starts > 0 then
                matched_idx = #starts
            end

            if matched_idx then
                local s = starts[matched_idx]
                table.remove(starts, matched_idx)
                if ch.time > s.time then
                    local out_title = (s.name ~= "Clip") and s.name
                        or (base_name ~= "Clip" and base_name or string.format("Cut_%d", #pairs + 1))
                    table.insert(pairs, {
                        start = s.time,
                        stop = ch.time,
                        name = out_title,
                    })
                end
            end
        end
    end

    table.sort(pairs, function(a, b)
        return a.start < b.start
    end)
    return pairs
end

-- Calculate crop filter parameters dynamically based on video pan/zoom and aspect ratio
local function get_crop_filter()
    if current_crop_ratio <= 0 and not current_crop_dims then
        return nil
    end

    local target_ratio = current_crop_ratio
    local osd_w = mp.get_property_number("osd-width")
    local osd_h = mp.get_property_number("osd-height")
    local raw_src_w = mp.get_property_number("video-params/w")
    local raw_src_h = mp.get_property_number("video-params/h")

    if not (osd_w and osd_h and raw_src_w and raw_src_h) then
        return nil
    end

    local rot = (
        mp.get_property_number("video-out-params/rotate")
        or mp.get_property_number("video-params/rotate")
        or mp.get_property_number("video-rotate")
        or 0
    ) % 360

    local raw_dw = mp.get_property_number("video-params/dw") or raw_src_w
    local raw_dh = mp.get_property_number("video-params/dh") or raw_src_h
    local src_w, src_h, v_dw, v_dh
    if rot == 90 or rot == 270 then
        src_w = raw_src_h
        src_h = raw_src_w
        v_dw = raw_dh
        v_dh = raw_dw
    else
        src_w = raw_src_w
        src_h = raw_src_h
        v_dw = raw_dw
        v_dh = raw_dh
    end
    local vid_aspect = v_dw / v_dh

    local vid_w, vid_h
    if (osd_w / osd_h) > vid_aspect then
        vid_h = osd_h
        vid_w = vid_h * vid_aspect
    else
        vid_w = osd_w
        vid_h = vid_w / vid_aspect
    end

    local comp_w, comp_h
    if current_crop_dims and current_crop_dims.w and current_crop_dims.h then
        local scale_src_to_disp_x = vid_w / src_w
        local scale_src_to_disp_y = vid_h / src_h
        comp_w = current_crop_dims.w * scale_src_to_disp_x
        comp_h = current_crop_dims.h * scale_src_to_disp_y
    elseif (vid_w / vid_h) > target_ratio then
        comp_h = vid_h
        comp_w = comp_h * target_ratio
    else
        comp_w = vid_w
        comp_h = comp_w / target_ratio
    end

    local scale_x = vid_w / src_w
    local scale_y = vid_h / src_h
    local zoom_log2 = mp.get_property_number("video-zoom") or 0
    local zoom = math.pow(2, zoom_log2)
    local pan_x = mp.get_property_number("video-pan-x") or 0
    local pan_y = mp.get_property_number("video-pan-y") or 0

    local S_total_x = scale_x * zoom
    local S_total_y = scale_y * zoom
    local v_disp_w = vid_w * zoom
    local v_disp_h = vid_h * zoom

    local shift_x = pan_x * osd_w
    local shift_y = pan_y * osd_h

    local d_x = (v_disp_w / 2) - (comp_w / 2) - shift_x
    local d_y = (v_disp_h / 2) - (comp_h / 2) - shift_y

    local crop_w = math.floor(comp_w / S_total_x)
    local crop_h = math.floor(comp_h / S_total_y)
    local crop_x = math.floor(d_x / S_total_x)
    local crop_y = math.floor(d_y / S_total_y)

    if crop_x < 0 then
        crop_w = crop_w + crop_x
        crop_x = 0
    end
    if crop_y < 0 then
        crop_h = crop_h + crop_y
        crop_y = 0
    end
    if crop_x + crop_w > src_w then
        crop_w = src_w - crop_x
    end
    if crop_y + crop_h > src_h then
        crop_h = src_h - crop_y
    end

    crop_w = crop_w - (crop_w % 2)
    crop_h = crop_h - (crop_h % 2)
    crop_x = crop_x - (crop_x % 2)
    crop_y = crop_y - (crop_y % 2)

    return string.format("crop=%d:%d:%d:%d", crop_w, crop_h, crop_x, crop_y)
end

-- Append video encoding and filter flags cleanly
local function append_video_encode_args(args, v_encoder, preset, is_gpu, final_vf)
    table.insert(args, "-c:v")
    table.insert(args, v_encoder)
    if is_gpu and v_encoder:find("nvenc") then
        table.insert(args, "-preset")
        table.insert(args, preset)
        table.insert(args, "-cq")
        table.insert(args, "19")
    elseif v_encoder ~= "gif" then
        table.insert(args, "-crf")
        table.insert(args, "18")
        table.insert(args, "-preset")
        table.insert(args, preset)
    end
    if final_vf then
        table.insert(args, "-vf")
        table.insert(args, final_vf)
    end
end

-- Run FFmpeg in background to cut or crop media
local function run_cut_in_bg(
    in_path,
    start_time,
    end_time,
    mode,
    custom_suffix,
    cached_streams,
    on_complete,
    is_batch,
    snap_state
)
    local is_url = is_remote_url(in_path)
    local dir, fname, base_name, ext

    if is_url then
        dir = (opts.download_path and opts.download_path ~= "") and opts.download_path or "~/Downloads"
        if dir:match("^~") then
            dir = mp.command_native({ "expand-path", dir }) or dir
        end
        if dir:sub(-1) ~= "/" and dir:sub(-1) ~= "\\" then
            dir = dir .. "/"
        end
        ensure_dir_exists(dir)
        local raw_title = mp.get_property("media-title") or "web_video"
        base_name = raw_title:gsub('[\\/:*?"<>|]', "_"):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
        local clean_url_path = in_path:gsub("[?#].*$", "")
        local url_ext = clean_url_path:match("%.([%a%d]+)$")
        local known_url_exts =
            { mkv = true, mp4 = true, webm = true, mov = true, avi = true, ts = true, flv = true, m4v = true }
        if url_ext and known_url_exts[url_ext:lower()] then
            ext = url_ext:lower()
        else
            local ffmt = (mp.get_property("file-format") or ""):lower()
            if ffmt:find("matroska", 1, true) then
                ext = "mkv"
            elseif ffmt:find("webm", 1, true) then
                ext = "webm"
            else
                ext = "mp4"
            end
        end
    else
        dir, fname = utils.split_path(in_path)
        base_name = fname:match("(.+)%.[^%.]+$") or fname
        ext = fname:match("^.+%.([^%.]+)$") or "mp4"
        local sub_mode = tostring(opts.save_in_subfolder or "no"):lower()
        local use_subfolder = (sub_mode == "yes" or sub_mode == "true") or (sub_mode == "smart" and is_batch == true)
        if use_subfolder then
            local sub = (opts.subfolder_name and opts.subfolder_name ~= "") and opts.subfolder_name or "Cuts"
            sub = sub:gsub('[\\/:*?"<>|]', "_")
            dir = dir .. sub .. "/"
            ensure_dir_exists(dir)
        end
    end

    local crop_filter = snap_state and snap_state.crop_filter or get_crop_filter()
    local is_cropping = (crop_filter ~= nil) and (mode ~= "audio")
    local ratio_str = snap_state and snap_state.ratio_str or get_ratio_string(current_crop_ratio)
    local is_exact_mode = (mode == "exact")

    -- Determine output container extension
    local out_ext = ext
    local configured_vid = opts.out_format_video or "mp4"
    if configured_vid:lower() == "auto" then
        configured_vid = ext
    end

    if mode == "audio" then
        out_ext = (opts.out_format_audio and opts.out_format_audio ~= "") and opts.out_format_audio or "m4a"
    elseif is_cropping and opts.out_format_crop and opts.out_format_crop ~= "" then
        out_ext = opts.out_format_crop
    else
        out_ext = configured_vid
    end

    -- Construct output filename
    local final_suffix
    if custom_suffix and custom_suffix ~= "" then
        final_suffix = custom_suffix:gsub('[\\/:*?"<>|]', "_")
        if is_cropping and ratio_str ~= "" and not final_suffix:find(ratio_str) then
            final_suffix = final_suffix .. "_" .. ratio_str
        end
    else
        local task_tag = is_cropping and ("Crop_" .. ratio_str)
            or (is_exact_mode and "ExactCut" or (mode == "audio" and "Audio" or (mode == "video" and "Video" or "Cut")))
        final_suffix = task_tag .. "_" .. os.date("%H%M%S")
    end

    local is_full = (custom_suffix and custom_suffix:find("^Full") ~= nil)
    local out_name = string.format("%s%s_%s.%s", dir, base_name, final_suffix, out_ext)
    local cut_duration = end_time - start_time
    if not is_full and cut_duration <= 0 then
        mp.osd_message("Error: End time must be > start time", 3)
        if on_complete then
            on_complete()
        end
        return
    end

    -- Video filters (Rotation + Crop)
    local rot = snap_state and snap_state.rot or ((mp.get_property_number("video-rotate") or 0) % 360)
    local rot_filter = nil
    if rot == 90 then
        rot_filter = "transpose=1"
    elseif rot == 180 then
        rot_filter = "hflip,vflip"
    elseif rot == 270 then
        rot_filter = "transpose=2"
    end

    local vf_list = {}
    if rot_filter then
        table.insert(vf_list, rot_filter)
    end
    if is_cropping and crop_filter then
        table.insert(vf_list, crop_filter)
    end
    local final_vf = (#vf_list > 0) and table.concat(vf_list, ",") or nil

    -- Determine stream copy capability
    local can_stream_copy = opts.fast_copy and (final_vf == nil) and not is_exact_mode

    -- Resolve encoders
    local v_encoder, preset, is_gpu, a_encoder = resolve_encoders(out_ext)

    local function execute_ffmpeg(input_sources)
        local with_subs = false
        local args = {
            get_ffmpeg_binary(),
            "-hide_banner",
            "-loglevel",
            "error",
            "-y",
        }

        for _, src in ipairs(input_sources) do
            if not is_full then
                table.insert(args, "-ss")
                table.insert(args, string.format("%.6f", start_time))
            end
            table.insert(args, "-i")
            table.insert(args, src)
        end

        if not is_full then
            table.insert(args, "-t")
            table.insert(args, string.format("%.6f", cut_duration))
        end

        -- Map streams: preserve all audio tracks for single-source inputs, or merge separate yt-dlp streams
        if #input_sources > 1 and mode ~= "audio" and mode ~= "video" then
            table.insert(args, "-map")
            table.insert(args, "0:v:0")
            table.insert(args, "-map")
            table.insert(args, "1:a:0")
        elseif #input_sources == 1 then
            if mode == "audio" then
                local o_ext = out_ext:lower()
                if o_ext == "m4a" or o_ext == "mp4" or o_ext == "mkv" then
                    table.insert(args, "-map")
                    table.insert(args, "0:a?")
                end
            elseif mode == "video" then
                table.insert(args, "-map")
                table.insert(args, "0:v:0")
            else
                table.insert(args, "-map")
                table.insert(args, "0:v:0")
                table.insert(args, "-map")
                table.insert(args, "0:a?")
                if opts.copy_subtitles and not is_url then
                    table.insert(args, "-map")
                    table.insert(args, "0:s?")
                end
            end
        end

        local mp4_safe_audio = { aac = true, mp3 = true, ac3 = true, eac3 = true, alac = true }
        local mp4_safe_video = { h264 = true, hevc = true, av1 = true, mpeg4 = true }
        local active_vcodec = (mp.get_property("current-tracks/video/codec") or mp.get_property("video-format") or ""):lower()
        local has_known_audio = false
        local all_audio_mp4_safe = true
        local track_list = mp.get_property_native("track-list") or {}
        for _, tr in ipairs(track_list) do
            if tr.type == "video" and active_vcodec == "" and tr.codec then
                active_vcodec = tr.codec:lower()
            elseif tr.type == "audio" and not tr.external and tr.codec then
                has_known_audio = true
                if not mp4_safe_audio[tr.codec:lower()] then
                    all_audio_mp4_safe = false
                end
            end
        end
        if not has_known_audio then
            local ac = (mp.get_property("current-tracks/audio/codec") or mp.get_property("audio-codec-name") or ""):lower()
            if ac ~= "" then
                has_known_audio = true
                all_audio_mp4_safe = (mp4_safe_audio[ac] == true)
            end
        end

        local function is_audio_copy_safe(target_ext)
            local o = target_ext:lower()
            if o == "mkv" or o == "mka" then
                return true
            end
            if o == "mp4" or o == "mov" or o == "m4v" or o == "m4a" then
                if has_known_audio then
                    return all_audio_mp4_safe
                end
                return o == ext:lower() or (o == "m4a" and ext:lower() == "mp4")
            end
            return o == ext:lower()
        end

        local function is_video_copy_safe(target_ext)
            local o = target_ext:lower()
            if o == ext:lower() or o == "mkv" then
                return true
            end
            if o == "mp4" or o == "mov" or o == "m4v" then
                return active_vcodec ~= "" and mp4_safe_video[active_vcodec] == true
            end
            return false
        end

        if mode == "audio" then
            table.insert(args, "-vn")
            if can_stream_copy and is_audio_copy_safe(out_ext) then
                table.insert(args, "-c:a")
                table.insert(args, "copy")
            else
                table.insert(args, "-c:a")
                table.insert(args, a_encoder)
                if a_encoder == "aac" or a_encoder == "libmp3lame" then
                    table.insert(args, "-b:a")
                    table.insert(args, "320k")
                end
            end
        elseif mode == "video" then
            table.insert(args, "-an")
            if can_stream_copy and is_video_copy_safe(out_ext) then
                table.insert(args, "-c:v")
                table.insert(args, "copy")
                table.insert(args, "-avoid_negative_ts")
                table.insert(args, "make_zero")
            else
                append_video_encode_args(args, v_encoder, preset, is_gpu, final_vf)
            end
        else -- normal or exact mode
            if can_stream_copy and is_video_copy_safe(out_ext) and is_audio_copy_safe(out_ext) then
                table.insert(args, "-c")
                table.insert(args, "copy")
                if not opts.copy_subtitles or out_ext:lower() ~= ext:lower() then
                    table.insert(args, "-sn")
                end
                table.insert(args, "-avoid_negative_ts")
                table.insert(args, "make_zero")
            else
                if can_stream_copy and is_video_copy_safe(out_ext) then
                    table.insert(args, "-c:v")
                    table.insert(args, "copy")
                    table.insert(args, "-avoid_negative_ts")
                    table.insert(args, "make_zero")
                else
                    append_video_encode_args(args, v_encoder, preset, is_gpu, final_vf)
                end

                if is_audio_copy_safe(out_ext) then
                    table.insert(args, "-c:a")
                    table.insert(args, "copy")
                else
                    table.insert(args, "-c:a")
                    table.insert(args, a_encoder)
                    if a_encoder == "aac" or a_encoder == "libmp3lame" then
                        table.insert(args, "-b:a")
                        table.insert(args, "320k")
                    end
                end

                if opts.copy_subtitles and not is_url then
                    local o = out_ext:lower()
                    local sub_codec = nil
                    if o == "mkv" or o == ext:lower() then
                        sub_codec = "copy"
                    elseif o == "mp4" or o == "mov" or o == "m4v" then
                        sub_codec = "mov_text"
                    end
                    if sub_codec then
                        table.insert(args, "-c:s")
                        table.insert(args, sub_codec)
                        with_subs = true
                    end
                else
                    table.insert(args, "-sn")
                end
            end
        end

        -- Add faststart for mp4/mov containers for seamless editor seeking
        local o_lower = out_ext:lower()
        if o_lower == "mp4" or o_lower == "mov" or o_lower == "m4v" or o_lower == "m4a" then
            table.insert(args, "-movflags")
            table.insert(args, "+faststart")
        end

        table.insert(args, out_name)

        local action_title = is_full and "Saving Full Video: "
            or (can_stream_copy and "Fast Cutting: " or (is_exact_mode and "Exact Rendering: " or "Rendering: "))
        mp.osd_message(action_title .. final_suffix, 3)

        local function run_ffmpeg(cmd_args, allow_retry)
            mp.command_native_async({
                name = "subprocess",
                playback_only = false,
                capture_stderr = true,
                args = cmd_args,
            }, function(success, result, error)
                if success and result.status == 0 then
                    last_cut_path = out_name
                    mp.osd_message("Saved: " .. final_suffix, 3)
                    if on_complete then
                        on_complete()
                    end
                    return
                end

                -- Retry once without subtitles if stream copy fails on subtitle codec
                if allow_retry then
                    local retry_args = {}
                    local skip_next = false
                    for _, a in ipairs(cmd_args) do
                        if skip_next then
                            skip_next = false
                        elseif a == "-c:s" then
                            skip_next = true
                        elseif a == out_name then
                            table.insert(retry_args, "-sn")
                            table.insert(retry_args, a)
                        else
                            table.insert(retry_args, a)
                        end
                    end
                    mp.msg.warn("Cut with subtitles failed, retrying without subtitles...")
                    run_ffmpeg(retry_args, false)
                    return
                end

                os.remove(out_name)
                local err_msg = (result and result.stderr and result.stderr ~= "") and result.stderr
                    or error
                    or "unknown"
                mp.msg.error("FFmpeg Cut failed: " .. tostring(err_msg))
                mp.osd_message("Cut failed!", 3)
                if on_complete then
                    on_complete()
                end
            end)
        end

        run_ffmpeg(args, with_subs)
    end

    if cached_streams and #cached_streams > 0 then
        execute_ffmpeg(cached_streams)
    elseif is_url then
        local raw_url = in_path:gsub("^ytdl://", "")
        if needs_ytdlp(raw_url) then
            mp.osd_message("Resolving stream URL...", 3)
            local ytdl_cmd = {
                opts.ytdlp_path or "yt-dlp",
                "-g",
                "--no-playlist",
                "-f",
                (mode == "audio") and "bestaudio[ext=m4a]/bestaudio/best"
                    or "bestvideo[ext*=mp4]+bestaudio/best[ext*=mp4]/best",
                raw_url,
            }

            mp.command_native_async({
                name = "subprocess",
                playback_only = false,
                capture_stdout = true,
                capture_stderr = true,
                args = ytdl_cmd,
            }, function(success, result, error)
                if not success or result.status ~= 0 or not result.stdout then
                    mp.osd_message("Failed to fetch stream URL!", 3)
                    mp.msg.error("yt-dlp error: " .. tostring(result and result.stderr or error))
                    if on_complete then
                        on_complete()
                    end
                    return
                end
                local streams = {}
                for line in result.stdout:gmatch("[^\r\n]+") do
                    local trimmed = line:gsub("^%s+", ""):gsub("%s+$", "")
                    if trimmed ~= "" then
                        table.insert(streams, trimmed)
                    end
                end
                if #streams == 0 then
                    mp.osd_message("No stream URLs found!", 3)
                    if on_complete then
                        on_complete()
                    end
                    return
                end
                execute_ffmpeg(streams)
            end)
        else
            execute_ffmpeg({ raw_url })
        end
    else
        execute_ffmpeg({ in_path })
    end
end

-- Parse a .bookmarks file to extract chapter data
local function read_bookmarks(path)
    local f = io.open(path, "r")
    if not f then
        return nil
    end
    local chapters = {}
    local current_mark = nil
    local timebase = 1000
    for line in f:lines() do
        line = line:gsub("%s+$", "")

        local tb_num, tb_den = line:match("^TIMEBASE=(%d+)/(%d+)")
        if tb_num and tb_den then
            timebase = tonumber(tb_den) / tonumber(tb_num)
        else
            local tb = line:match("^TIMEBASE=(%d+)")
            if tb then
                timebase = tonumber(tb) or timebase
            end
        end

        if line:match("%[CHAPTER%]") then
            if current_mark and current_mark.time then
                if
                    not (
                        current_mark.time <= 0.1
                        and (current_mark.title == " " or current_mark.title == "" or current_mark.title == "Intro")
                    )
                then
                    table.insert(chapters, current_mark)
                end
            end
            current_mark = {}
        elseif current_mark then
            local t_start = line:match("^START=(%d+)")
            if t_start then
                current_mark.time = tonumber(t_start) / timebase
            end
            local title = line:match("^title=(.*)")
            if title then
                current_mark.title = title
            end
        end
    end
    if current_mark and current_mark.time then
        if
            not (
                current_mark.time <= 0.1
                and (current_mark.title == " " or current_mark.title == "" or current_mark.title == "Intro")
            )
        then
            table.insert(chapters, current_mark)
        end
    end
    f:close()
    table.sort(chapters, function(a, b)
        return a.time < b.time
    end)
    return chapters
end

-- Write chapter data to a .bookmarks file
local function write_bookmarks(path, chapters)
    local f = io.open(path, "w")
    if not f then
        return false
    end
    f:write(";FFMETADATA1\n")
    local duration = mp.get_property_number("duration") or 0
    for i, chap in ipairs(chapters) do
        local next_time = (chapters[i + 1] and chapters[i + 1].time) or duration
        f:write("[CHAPTER]\nTIMEBASE=1/1000\n")
        f:write("START=" .. math.floor((chap.time * 1000) + 0.5) .. "\n")
        f:write("END=" .. math.floor((next_time * 1000) + 0.5) .. "\n")
        f:write("title=" .. (chap.title or ("Chapter " .. i)) .. "\n\n")
    end
    f:close()
    return true
end

-- Resolve base path for .bookmarks files (supports both local files and online URLs)
local function get_bookmark_base_path(in_path)
    if is_remote_url(in_path) then
        local dir = (opts.download_path and opts.download_path ~= "") and opts.download_path or "~/Downloads"
        if dir:match("^~") then
            dir = mp.command_native({ "expand-path", dir }) or dir
        end
        if dir:sub(-1) ~= "/" and dir:sub(-1) ~= "\\" then
            dir = dir .. "/"
        end
        ensure_dir_exists(dir)
        local raw_title = mp.get_property("media-title") or "web_video"
        local base_name = raw_title:gsub('[\\/:*?"<>|]', "_"):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
        return dir .. base_name
    else
        local dir, fname = utils.split_path(in_path)
        local base_name = fname:match("(.+)%.[^%.]+$") or fname
        return dir .. base_name
    end
end

-- Extract internal chapters to .bookmarks file
local function extract_normal()
    local in_path = mp.get_property("path")
    if not in_path then
        return
    end

    local chapters = orig_chapters or {}
    if #chapters == 0 then
        mp.osd_message("No chapters to extract", 2)
        return
    end

    local base_path = get_bookmark_base_path(in_path)
    local path = base_path .. ".bookmarks"

    local counter = 1
    local f = io.open(path, "r")
    if f then
        f:close()
        while true do
            path = base_path .. "_" .. counter .. ".bookmarks"
            local f_test = io.open(path, "r")
            if not f_test then
                break
            end
            f_test:close()
            counter = counter + 1
        end
    end

    if write_bookmarks(path, chapters) then
        mp.osd_message("Extracted: " .. path:match("([^/\\]+)$"), 3)
    end
end

-- Merge internal chapters with existing .bookmarks file
local function extract_merge()
    local in_path = mp.get_property("path")
    if not in_path then
        return
    end

    local int_chaps = orig_chapters or {}
    if #int_chaps == 0 then
        mp.osd_message("No chapters to merge", 2)
        return
    end

    local path = get_bookmark_base_path(in_path) .. ".bookmarks"

    local ext_chaps = read_bookmarks(path) or {}
    local added = 0

    for _, ic in ipairs(int_chaps) do
        local is_dup = false
        for _, ec in ipairs(ext_chaps) do
            if math.abs(ic.time - ec.time) < 0.05 then
                is_dup = true
                break
            end
        end
        if not is_dup then
            table.insert(ext_chaps, { time = ic.time, title = ic.title })
            added = added + 1
        end
    end

    if added > 0 then
        table.sort(ext_chaps, function(a, b)
            return a.time < b.time
        end)
        if write_bookmarks(path, ext_chaps) then
            mp.osd_message("Merged " .. added .. " chapters", 3)
        end
    else
        mp.osd_message("No new chapters to merge", 2)
    end
end

-- Toggle internal chapters and external bookmarks
local function toggle_chapters()
    local in_path = mp.get_property("path")
    if not in_path then
        return
    end

    if showing_external then
        mp.set_property_native("chapter-list", orig_chapters or {})
        showing_external = false
        mp.set_property_bool("user-data/stbx/external-bookmarks-active", false)
        mp.osd_message("Previewing: Internal Chapters", 2)
    else
        local base_path = get_bookmark_base_path(in_path)
        local b_paths = { base_path .. ".bookmarks", in_path .. ".bookmarks" }

        local ext_chaps = nil
        for _, bp in ipairs(b_paths) do
            ext_chaps = read_bookmarks(bp)
            if ext_chaps and #ext_chaps > 0 then
                break
            end
        end

        if ext_chaps and #ext_chaps > 0 then
            mp.set_property_native("chapter-list", ext_chaps)
            showing_external = true
            mp.set_property_bool("user-data/stbx/external-bookmarks-active", true)
            mp.osd_message("Previewing: External Bookmarks (" .. #ext_chaps .. ")", 2)
        else
            mp.osd_message("No external bookmarks found", 2)
        end
    end
end

-- Main cut executor (A-B loop marks, crop, or chapter segments)
local function execute_cut(mode)
    local in_path = mp.get_property("path")
    if not in_path then
        return
    end

    local manual_start = mp.get_property_number("ab-loop-a")
    local manual_end = mp.get_property_number("ab-loop-b")

    -- 1. Top priority: A-B loop marks
    if manual_start and manual_end then
        if manual_start >= manual_end then
            mp.osd_message("Error: Mark A must be before Mark B", 3)
            return
        end
        enqueue_job(function(done)
            run_cut_in_bg(in_path, manual_start, manual_end, mode, nil, nil, done)
        end)
        mp.set_property("ab-loop-a", "no")
        mp.set_property("ab-loop-b", "no")
        return
    elseif manual_start or manual_end then
        mp.osd_message("Please set both A [ and B ] marks", 2)
        return
    end

    -- 2. Secondary priority: Chapters matching Start/End or S/E pairs
    local chapters = get_filtered_chapters(mp.get_property_native("chapter-list") or {})
    local pairs = extract_chapter_pairs(chapters)

    if #pairs > 0 then
        local is_url = is_remote_url(in_path)
        local raw_url = is_url and in_path:gsub("^ytdl://", "") or nil

        -- Snapshot crop/rotation state before queuing batch jobs
        local snap_state = {
            crop_filter = get_crop_filter(),
            ratio_str = get_ratio_string(current_crop_ratio),
            rot = (mp.get_property_number("video-rotate") or 0) % 360,
        }

        -- Helper to dispatch batch jobs
        local function queue_pairs(streams)
            local is_batch = (#pairs > 1)
            mp.osd_message(string.format("Queued %d bookmark clips...", #pairs), 2)
            for _, p in ipairs(pairs) do
                enqueue_job(function(done)
                    run_cut_in_bg(in_path, p.start, p.stop, mode, p.name, streams, done, is_batch, snap_state)
                end)
            end
        end

        -- Resolve online streams once before starting batch jobs
        if is_url and needs_ytdlp(raw_url) then
            mp.osd_message("Resolving stream URL for bookmarks...", 3)
            local ytdl_cmd = {
                opts.ytdlp_path or "yt-dlp",
                "-g",
                "--no-playlist",
                "-f",
                (mode == "audio") and "bestaudio[ext=m4a]/bestaudio/best"
                    or "bestvideo[ext*=mp4]+bestaudio/best[ext*=mp4]/best",
                raw_url,
            }
            mp.command_native_async({
                name = "subprocess",
                playback_only = false,
                capture_stdout = true,
                capture_stderr = true,
                args = ytdl_cmd,
            }, function(success, result, error)
                if not success or result.status ~= 0 or not result.stdout then
                    mp.osd_message("Failed to fetch stream URL!", 3)
                    return
                end
                local streams = {}
                for line in result.stdout:gmatch("[^\r\n]+") do
                    local trimmed = line:gsub("^%s+", ""):gsub("%s+$", "")
                    if trimmed ~= "" then
                        table.insert(streams, trimmed)
                    end
                end
                if #streams == 0 then
                    mp.osd_message("No stream URLs found!", 3)
                    return
                end
                queue_pairs(streams)
            end)
        else
            queue_pairs(nil)
        end
        return
    end

    -- 3. Third priority: Crop entire video if guide is active without marks/chapters
    if current_crop_ratio > 0 or current_crop_dims then
        local w = mp.get_property_number("video-params/w")
        local h = mp.get_property_number("video-params/h")
        local orig_ratio = (w and h and h > 0) and (w / h) or 0

        if current_crop_dims and w and h and (w == current_crop_dims.w and h == current_crop_dims.h) then
            mp.osd_message("Guide resolution matches original. Skipping re-encode!", 3)
            return
        elseif not current_crop_dims and math.abs(orig_ratio - current_crop_ratio) < 0.01 then
            mp.osd_message("Guide ratio matches original. Skipping re-encode!", 3)
            return
        end

        local duration = mp.get_property_number("duration") or 0
        mp.osd_message("Cropping entire video...", 2)
        enqueue_job(function(done)
            run_cut_in_bg(in_path, 0, duration, mode, nil, nil, done)
        end)
        return
    end

    -- If no A-B marks and no Start/End pairs: do not cut randomly
    mp.osd_message("No A-B marks or Start/End chapter pairs found", 2)
end

-- Save or download full video without needing A-B marks
local function save_full_video()
    local in_path = mp.get_property("path")
    if not in_path then
        mp.osd_message("No video playing", 2)
        return
    end

    local duration = mp.get_property_number("duration") or 0
    enqueue_job(function(done)
        run_cut_in_bg(in_path, 0, duration, "normal", "Full_" .. os.date("%H%M%S"), nil, done)
    end)
end

-- UOSC Cut Options Menu with dynamic duration title and clean hints
local function open_cut_menu()
    local a_mark = mp.get_property_number("ab-loop-a")
    local b_mark = mp.get_property_number("ab-loop-b")
    local crop_filter = get_crop_filter()
    local is_cropping = (crop_filter ~= nil)
    local ratio_str = get_ratio_string(current_crop_ratio)
    local crop_tag = (is_cropping and ratio_str ~= "") and (" [Crop " .. ratio_str .. "]") or ""

    local status_title = "Cut Options" .. crop_tag
    if a_mark and b_mark and b_mark > a_mark then
        status_title = string.format(
            "Cut A-B (%s → %s | %.2fs)%s",
            format_time(a_mark),
            format_time(b_mark),
            b_mark - a_mark,
            crop_tag
        )
    else
        local chapters = get_filtered_chapters(mp.get_property_native("chapter-list") or {})
        local pairs = extract_chapter_pairs(chapters)
        if #pairs > 0 then
            status_title = string.format("Cut Bookmarks (%d pairs ready)%s", #pairs, crop_tag)
        end
    end

    local fast_hint = (opts.fast_copy and not is_cropping) and "Instant Copy" or "Fast Copy"
    local enc_name = (opts.encoder and opts.encoder ~= "") and opts.encoder:upper() or "GPU"

    local menu_items = {
        { title = "Cut Video + Audio (Fast Copy)", hint = fast_hint, value = "script-message cutter-cut normal" },
        { title = "Cut Video + Audio (Exact Frame)", hint = enc_name, value = "script-message cutter-cut exact" },
        { title = "Cut Audio Only", hint = opts.out_format_audio or "m4a", value = "script-message cutter-cut audio" },
        { title = "Cut Video Only (No Audio)", hint = "Video only", value = "script-message cutter-cut video" },
        { title = "Download / Save Full Video", hint = "Full", value = "script-message cutter-save-full" },
    }

    if a_mark or b_mark then
        table.insert(
            menu_items,
            { title = "Clear Marks [A-B]", hint = "Reset", value = "script-message cutter-clear-marks" }
        )
    end

    if last_cut_path and last_cut_path ~= "" then
        table.insert(
            menu_items,
            { title = "Reveal Last Cut in Explorer", hint = "Explorer", value = "script-message cutter-reveal-last" }
        )
    end

    mp.commandv(
        "script-message-to",
        "uosc",
        "open-menu",
        utils.format_json({ title = status_title, items = menu_items })
    )
end

-- UOSC Extract Bookmarks Menu
local function open_extract_menu()
    local chapters = orig_chapters or {}
    local menu_title = string.format("Extract Bookmarks (%d chapters)", #chapters)
    local menu_items = {
        { title = "Extract to New File", hint = ".bookmarks", value = "script-message cutter-extract normal" },
        { title = "Merge with Existing File", hint = "Merge", value = "script-message cutter-extract merge" },
    }
    mp.commandv("script-message-to", "uosc", "open-menu", utils.format_json({ title = menu_title, items = menu_items }))
end

-- Register Script Messages
mp.register_script_message("update-crop-ratio", function(ratio_str)
    current_crop_ratio = tonumber(ratio_str) or 0
end)
mp.register_script_message("update-crop-dims", function(w_str, h_str)
    local w = tonumber(w_str)
    local h = tonumber(h_str)
    if w and h and w > 0 and h > 0 then
        current_crop_dims = { w = w, h = h }
    else
        current_crop_dims = nil
    end
end)

mp.register_script_message("cutter-cut", execute_cut)
mp.register_script_message("cutter-save-full", save_full_video)
mp.register_script_message("cutter-clear-marks", clear_marks)
mp.register_script_message("cutter-jump-start", function()
    jump_to_mark("START")
end)
mp.register_script_message("cutter-jump-end", function()
    jump_to_mark("END")
end)
mp.register_script_message("cutter-reveal-last", function()
    reveal_file(last_cut_path)
end)
mp.register_script_message("cutter-extract", function(mode)
    if mode == "normal" then
        extract_normal()
    else
        extract_merge()
    end
end)
mp.register_script_message("cutter-switch-chapters", toggle_chapters)
mp.register_script_message("cutter-menu-cut", open_cut_menu)
mp.register_script_message("cutter-menu-extract", open_extract_menu)

-- Register Bindable Script Actions for input.conf
mp.add_key_binding(nil, "mark_start", function()
    set_mark("START")
end)
mp.add_key_binding(nil, "mark_end", function()
    set_mark("END")
end)
mp.add_key_binding(nil, "jump_start", function()
    jump_to_mark("START")
end)
mp.add_key_binding(nil, "jump_end", function()
    jump_to_mark("END")
end)
mp.add_key_binding(nil, "mark_clear", clear_marks)
mp.add_key_binding(nil, "menu_cut", open_cut_menu)
mp.add_key_binding(nil, "menu_extract", open_extract_menu)
mp.add_key_binding(nil, "switch_chapters", toggle_chapters)
mp.add_key_binding(nil, "save_full", save_full_video)

-- Reset file-specific state when a new file loads
mp.register_event("file-loaded", function()
    if not mp.get_property_bool("user-data/stbx/external-bookmarks-active", false) then
        orig_chapters = get_filtered_chapters(mp.get_property_native("chapter-list") or {})
        showing_external = false
    else
        showing_external = true
    end
end)

mp.observe_property("user-data/stbx/external-bookmarks-active", "bool", function(_, active)
    if active == true then
        showing_external = true
    elseif active == false then
        showing_external = false
    end
end)
