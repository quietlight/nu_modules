# strip-session-images.nu — reclaim disk by replacing base64 images in op session logs with a short text placeholder.
#
# Usage:
#   use ~/nu_modules/strip-session-images.nu
#   strip-session-images                 # dry run: per-file table + files, images, MB before -> after
#   strip-session-images --apply         # rewrite in place
#   strip-session-images DIR --apply     # another session tree (default ~/.op_global/sessions)
#
# op saves every image it sends in the session log as base64, so image-heavy runs (spectrogram
# or trail-cam queries) grow ~/.op_global/sessions by GBs. op itself stays as it is: a fresh
# session keeps its images, so you can branch off an example image. Strip images from old
# sessions once they're no longer needed.
#
# What it does:
# - Each image block {"type":"image","mimeType":..,"data":<base64>} in message.content becomes a
#   text block "[image deleted YYYY-MM-DD: image/png, 18 KB, sha256 <hex>]". A text block, not an
#   image with dummy data, so sessions still load, list (`op --list messages`) and can be resumed
#   or branched; the model just sees the placeholder text where the image used to be.
# - Session logs never store the image's file name. The sha256 of the decoded bytes is what
#   matches an image back to a file on disk (`sha256sum`).
# - Lines without images are left byte for byte. Each file is rewritten atomically (tmp + rename)
#   and keeps its mode and mtime. Already-stripped images are text, so a rerun does nothing.
# - Don't run it while op is writing a session: --apply refuses if `pgrep -x op` finds one,
#   unless --force.
#
# First run, 2026-11-07: 94 files, 14,207 images, 949 MB -> 46 MB.

# Python-style floor size string: "18 KB", "3 MB", "512 B".
def size-str [n: int]: nothing -> string {
    if $n >= 1048576 { $"($n // 1048576) MB" } else if $n >= 1024 { $"($n // 1024) KB" } else { $"($n) B" }
}

# Base type name ("list" also for tables, "record", "string", ...).
def is-type [v: any, t: string]: nothing -> bool { ($v | describe -d | get type) == $t }

# Placeholder text block for one image block.
def placeholder [b: record, today: string]: nothing -> record {
    let info = try {
        let img = $b.data | decode base64
        {size: ($img | bytes length), hash: ($img | hash sha256)}
    } catch {
        {size: ($b.data | str length -b), hash: "undecodable"}
    }
    let mime = $b | get -o mimeType | default "?"
    {type: "text", text: $"[image deleted ($today): ($mime), (size-str $info.size), sha256 ($info.hash)]"}
}

# Strip one JSONL line. Returns {line, hits}; line is unchanged when hits == 0.
def strip-line [line: string, today: string]: nothing -> record {
    if not ($line | str contains '"image"') { return {line: $line, hits: 0} }
    let o = try { $line | from json } catch { return {line: $line, hits: 0} }
    if not (is-type $o record) { return {line: $line, hits: 0} }
    let c = $o | get -o message.content
    if not (is-type $c list) { return {line: $line, hits: 0} }
    let blocks = $c | each {|b|
        if (is-type $b record) and ($b | get -o type) == "image" and (is-type ($b | get -o data) string) {
            {hit: true, block: (placeholder $b $today)}
        } else {
            {hit: false, block: $b}
        }
    }
    let hits = $blocks | where hit | length
    if $hits == 0 { return {line: $line, hits: 0} }
    let out = $o | upsert message.content ($blocks | get block) | to json --raw
    $out | from json | ignore  # must still parse
    {line: $out, hits: $hits}
}

# Strip base64 images out of op session logs (DIR/**/*.jsonl). Dry run unless --apply.
export def main [
    dir?: path    # session tree (default ~/.op_global/sessions)
    --apply       # rewrite files in place
    --force       # apply even if an op process is running
]: nothing -> table {
    let root = $dir | default ("~/.op_global/sessions" | path expand)
    if $apply and not $force and (^pgrep -x op | complete | get exit_code) == 0 {
        error make {msg: "an op process is running (pgrep -x op); stop it or pass --force"}
    }
    let today = date now | format date "%Y-%m-%d"
    cd $root
    let results = glob **/*.jsonl | each {|p|
        let raw = open --raw $p
        if not ($raw | str contains '"image"') { return null }
        # split row keeps a trailing "" so join restores the final newline exactly
        let rows = $raw | split row "\n" | each {|l| strip-line $l $today }
        let hits = $rows | get hits | math sum
        if $hits == 0 { return null }
        let new = $rows | get line | str join "\n"
        if $apply {
            let tmp = $p + ".strip-tmp"
            $new | save --raw --force $tmp
            ^chmod --reference $p $tmp
            touch --reference $p $tmp
            mv --force $tmp $p
        }
        {file: ($p | path relative-to $root), images: $hits,
         before: ($raw | str length -b | into filesize), after: ($new | str length -b | into filesize)}
    } | compact
    let total = {|col| $results | get -o $col | default [] | each { into int } | append 0 | math sum }
    let mb = {|col| (do $total $col) / 1048576 | math round }
    let label = if $apply { "APPLIED" } else { "DRY RUN (add --apply)" }
    print $"($label): ($results | length) files, (do $total images) images, (do $mb before) MB -> (do $mb after) MB"
    $results
}
