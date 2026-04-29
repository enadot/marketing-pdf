#!/usr/bin/env bash
# gemini-image-ref.sh — Generate an image via Gemini 3 Pro Image Preview
#
# Usage:
#   gemini-image-ref.sh <prompt> <aspect_ratio> <output_path> [reference_image_path]
#
# Args:
#   prompt               Text prompt for image generation
#   aspect_ratio         One of: 1:1  9:16  16:9  4:3  3:4  4:5
#   output_path          Where to save the decoded PNG/JPEG
#   reference_image_path (optional) Path to a reference image attached as inline_data
#
# Requires:
#   GEMINI_API_KEY  environment variable
#   curl, perl (MIME::Base64 — core module, available everywhere)

set -euo pipefail

# ── Args ──────────────────────────────────────────────────────────────────────
if [[ $# -lt 3 ]]; then
  echo "Usage: $0 <prompt> <aspect_ratio> <output_path> [reference_image_path]" >&2
  exit 1
fi

PROMPT="$1"
ASPECT_RATIO="$2"
OUTPUT_PATH="$3"
REF_IMAGE="${4:-}"

# ── Validate env ───────────────────────────────────────────────────────────────
if [[ -z "${GEMINI_API_KEY:-}" ]]; then
  echo "Error: GEMINI_API_KEY is not set." >&2
  exit 1
fi

API_URL="https://generativelanguage.googleapis.com/v1beta/models/gemini-3-pro-image-preview:generateContent?key=${GEMINI_API_KEY}"

# ── Build JSON payload with Perl ───────────────────────────────────────────────
# Perl's MIME::Base64 is a core module — works on Linux, macOS, and Git Bash on Windows.
# We build JSON by hand to avoid requiring non-core modules.

PAYLOAD=$(perl -MMIME::Base64 -e '
use strict;
use warnings;

my ($prompt, $aspect, $ref_path) = @ARGV;

# Escape the prompt string for embedding in JSON
sub json_str {
    my ($s) = @_;
    $s =~ s/\\/\\\\/g;
    $s =~ s/"/\\"/g;
    $s =~ s/\n/\\n/g;
    $s =~ s/\r/\\r/g;
    $s =~ s/\t/\\t/g;
    # Escape remaining control characters U+0000–U+001F
    $s =~ s/([\x00-\x1f])/sprintf("\\u%04x", ord($1))/ge;
    return $s;
}

my $escaped_prompt = json_str($prompt);

# Build the parts array
my $parts;
if ($ref_path && -f $ref_path) {
    # Read binary image file
    open(my $fh, "<:raw", $ref_path) or die "Cannot open reference image $ref_path: $!\n";
    local $/;
    my $raw = <$fh>;
    close($fh);

    my $b64 = encode_base64($raw, "");  # no line breaks

    # Detect MIME type from extension
    my $mime = "image/jpeg";
    if    ($ref_path =~ /\.png$/i)  { $mime = "image/png";  }
    elsif ($ref_path =~ /\.gif$/i)  { $mime = "image/gif";  }
    elsif ($ref_path =~ /\.webp$/i) { $mime = "image/webp"; }
    elsif ($ref_path =~ /\.bmp$/i)  { $mime = "image/bmp";  }

    $parts = qq([)
           . qq({"text":"$escaped_prompt"},)
           . qq({"inline_data":{"mime_type":"$mime","data":"$b64"}})
           . qq(]);
} else {
    $parts = qq([{"text":"$escaped_prompt"}]);
}

print qq({"contents":[{"parts":$parts}],"generationConfig":{"responseModalities":["IMAGE"],"imageConfig":{"aspectRatio":"$aspect"}}});
' "$PROMPT" "$ASPECT_RATIO" "$REF_IMAGE")

# ── Call the API ───────────────────────────────────────────────────────────────
TMPFILE=$(mktemp /tmp/gemini-response-XXXXXX.json)
trap 'rm -f "$TMPFILE"' EXIT

HTTP_STATUS=$(curl -s -o "$TMPFILE" -w "%{http_code}" \
  -X POST "$API_URL" \
  -H "Content-Type: application/json" \
  -d "$PAYLOAD")

if [[ "$HTTP_STATUS" != "200" ]]; then
  echo "Error: Gemini API returned HTTP $HTTP_STATUS" >&2
  cat "$TMPFILE" >&2
  exit 1
fi

# ── Decode the image from the response ────────────────────────────────────────
# The response looks like:
#   {"candidates":[{"content":{"parts":[{"inlineData":{"mimeType":"image/png","data":"BASE64..."}}]}}]}
# We extract the first base64 data value — base64 chars are [A-Za-z0-9+/=] so safe to regex-grab.

perl -MMIME::Base64 -e '
use strict;
use warnings;

my $output = $ARGV[0];

local $/;
my $resp = <STDIN>;

# Try both camelCase (inlineData) and snake_case (inline_data) response fields
if ($resp =~ /"(?:inlineData|inline_data)"\s*:\s*\{[^}]*"data"\s*:\s*"([A-Za-z0-9+\/=\n]+)"/) {
    my $b64 = $1;
    $b64 =~ s/\s+//g;  # strip any whitespace / newlines inside the base64 blob
    my $img = decode_base64($b64);
    open(my $fh, ">:raw", $output) or die "Cannot write to $output: $!\n";
    print $fh $img;
    close($fh);
    print "Saved image to $output\n";
} elsif ($resp =~ /"data"\s*:\s*"([A-Za-z0-9+\/=\n]+)"/) {
    # Fallback: grab the first "data" field that looks like base64
    my $b64 = $1;
    $b64 =~ s/\s+//g;
    my $img = decode_base64($b64);
    open(my $fh, ">:raw", $output) or die "Cannot write to $output: $!\n";
    print $fh $img;
    close($fh);
    print "Saved image to $output\n";
} else {
    print STDERR "Error: No image data found in API response.\n";
    print STDERR $resp, "\n";
    exit 1;
}
' "$OUTPUT_PATH" < "$TMPFILE"
