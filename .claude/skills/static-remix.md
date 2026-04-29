# static-remix

Turn a PDF of winning competitor static ads into on-brand recreations for your product using Gemini 3 Pro Image Preview (Nano Banana Pro).

## Prerequisites
- `pip install pymupdf` (PyMuPDF / fitz)
- `GEMINI_API_KEY` environment variable set
- curl and perl available in PATH

---

## Pipeline — follow every step in order, never skip any

### STEP 1 — Setup

Ask the user for the PDF path if they haven't already provided one in their message.

Create a dated run folder and set RUN_DIR for the rest of this session:

```bash
RUN_DIR="$HOME/.claude/skills/static-remix/runs/$(date +%Y%m%d-%H%M)"
mkdir -p "$RUN_DIR/extracted_images" "$RUN_DIR/production"
echo "Run folder: $RUN_DIR"
```

---

### STEP 2 — Extract images from PDF (PyMuPDF)

Write `$RUN_DIR/extract.py` with the following content and run it with `python3 "$RUN_DIR/extract.py"`:

```python
import fitz, os, json
from collections import Counter

PDF_PATH = "__PDF_PATH__"          # filled in by Claude before writing
OUTPUT_DIR = "__OUTPUT_DIR__"      # $RUN_DIR/extracted_images

doc = fitz.open(PDF_PATH)

# Auto-detect heading font: the font that appears on the most distinct pages
# in short text spans (3–60 chars). Short spans on many pages = recurring label font.
font_page_set = {}
for page_num, page in enumerate(doc):
    for block in page.get_text("dict")["blocks"]:
        if block["type"] != 0:
            continue
        for line in block["lines"]:
            for span in line["spans"]:
                txt = span["text"].strip()
                if 3 < len(txt) < 60:
                    f = span["font"]
                    font_page_set.setdefault(f, set()).add(page_num)

heading_font = max(font_page_set, key=lambda f: len(font_page_set[f])) if font_page_set else None
print(f"Detected heading font: {heading_font}")

images_info = []
seen_xrefs = set()

for page_num, page in enumerate(doc):
    blocks = page.get_text("dict")["blocks"]

    # Collect headings: (y_top, text)
    headings = []
    for block in blocks:
        if block["type"] != 0:
            continue
        for line in block["lines"]:
            for span in line["spans"]:
                txt = span["text"].strip()
                if heading_font and heading_font in span["font"] and 3 < len(txt) < 60:
                    headings.append((block["bbox"][1], txt))

    for img in page.get_images(full=True):
        xref = img[0]
        if xref in seen_xrefs:
            continue
        seen_xrefs.add(xref)

        base_img = doc.extract_image(xref)
        img_bytes = base_img["image"]
        img_ext   = base_img["ext"]

        # Skip tiny images (icons / bullets) under 5 KB
        if len(img_bytes) < 5_000:
            continue

        # Find nearest heading above the image on this page
        rects = page.get_image_rects(xref)
        img_y  = rects[0].y0 if rects else 9999
        above  = [(y, h) for y, h in headings if y <= img_y]
        if above:
            label = above[-1][1]
        elif headings:
            label = headings[0][1]
        else:
            label = "UNKNOWN"

        safe = "".join(c if c.isalnum() or c in " -_" else "_" for c in label).strip()
        idx  = len(images_info)
        fname = f"img{idx+1:03d}_p{page_num+1:02d}_{safe[:40]}.{img_ext}"
        fpath = os.path.join(OUTPUT_DIR, fname)
        with open(fpath, "wb") as f:
            f.write(img_bytes)
        images_info.append({"file": fname, "page": page_num + 1, "label": label})
        print(f"  Extracted: {fname}")

with open(os.path.join(OUTPUT_DIR, "images_meta.json"), "w") as f:
    json.dump(images_info, f, indent=2)

frameworks = list(dict.fromkeys(i["label"] for i in images_info))
print(f"\nTotal images extracted: {len(images_info)}")
print(f"Frameworks detected:    {frameworks}")
```

Before writing the file, replace `__PDF_PATH__` with the actual PDF path and `__OUTPUT_DIR__` with `$RUN_DIR/extracted_images`. After running, read `$RUN_DIR/extracted_images/images_meta.json` to get the framework list.

---

### STEP 3 — Collect production parameters (ALL FOUR QUESTIONS REQUIRED)

Use AskUserQuestion for each of the four questions below. **Never skip any of them and never silently default any value.**

Load the tool first:
```
ToolSearch("select:AskUserQuestion")
```

**3a. Product URL** — Ask: "What is your product page URL? (required — I'll fetch copy and images from it)"

**3b. Total images** — Ask: "How many images do you want generated in total? (e.g. 10, 50, 100)"

**3c. Variations per concept** — Ask: "How many variations per concept? (usually 2 — each variation changes one axis, like camera angle or overlay wording)"

**3d. Per-framework split** — Show the frameworks you detected in Step 2 and ask:
"Here are the ad frameworks I found in the PDF: [list them]. How many images from each framework? You can say something like '20 US VS THEM, 10 BOLD CLAIM, 10 Before & After, 10 TESTIMONIAL' or 'even split across all frameworks'."

**Validation:** After collecting all four answers:
- Parse the per-framework counts (if "even split", divide total_images among frameworks evenly).
- Verify: sum(per_framework_counts) × variations_per_concept = total_images.
- If it doesn't add up, show the user exactly what the mismatch is (e.g. "You specified 40 images across frameworks × 2 variations = 80, but your total was 100") and use AskUserQuestion to ask them to fix the numbers before continuing.

Compute and display:
```
concepts = total_images / variations_per_concept
estimated_cost = total_images × $0.25
```

If estimated_cost > $10, use AskUserQuestion to confirm: "Estimated cost is $X.XX for N images. Proceed?"

Save the validated plan to `$RUN_DIR/plan.json`:
```json
{
  "product_url": "...",
  "total_images": N,
  "variations_per_concept": N,
  "concepts": N,
  "per_framework": {"FRAMEWORK_NAME": count, ...},
  "estimated_cost_usd": N
}
```

---

### STEP 4 — Fetch product page and product photo

1. **Fetch the product URL** using WebFetch. Extract: headline/tagline, pricing, offer/discount copy, key claims, and any numbers you'll use in ad copy.

2. **Get the product image URL:**
   - For Shopify stores: fetch `<base_url>.json` (e.g. `https://example.myshopify.com/products/product-handle.json`). The `product.images[0].src` field gives the primary photo URL.
   - For non-Shopify: locate the primary product photo URL from the HTML (look for `og:image` meta tag or the main product `<img>`).

3. **Download the product photo:**
   ```bash
   curl -L -o "$RUN_DIR/product_photo.jpg" "IMAGE_URL_HERE"
   ```
   If it's a PNG, save as `.png` instead and update references throughout.

4. **CRITICAL — View the photo and write a visual brief:**
   Use the Read tool to open `$RUN_DIR/product_photo.jpg`. You MUST view the actual image — do not describe the product from text alone. Write a concrete visual description covering:
   - Package/bottle shape and dominant color(s)
   - Cap/lid color and apparent material finish
   - Label typography style (serif/sans, bold/light, all-caps/mixed)
   - Label color(s) and any gradient or pattern
   - Capsule, softgel, tablet, or powder color (if visible)
   - Overall brand palette (list 2–4 hex-approximate colors)
   - Any distinctive visual elements (foil, embossing, unique shape)

   Save this to `$RUN_DIR/product_visual_brief.txt`. This brief goes into every image generation prompt.

---

### STEP 5 — Source image teardowns

For each framework in the user's plan, select 1–2 representative source images from `$RUN_DIR/extracted_images/`. Use the Read tool to view each image, then write a teardown covering:
- **Framework**: name exactly as detected
- **Psychological hook**: why does this ad work? (fear of loss, social proof, contrast, authority, etc.)
- **Visual elements to keep**: layout, color contrast approach, image composition
- **Copy elements to keep**: structure, tone, any universally effective phrases
- **Brand swap notes**: what changes for the user's product specifically

Append all teardowns to `$RUN_DIR/teardowns.txt`.

---

### STEP 6 — Write production briefs

For each concept (total_images ÷ variations_per_concept concepts total), write a production brief.
Distribute concepts across frameworks according to the user's per-framework plan.

Each brief must contain:
- `concept_id`: concept_01, concept_02, … (zero-padded)
- `framework`: exact framework name
- `scene_description`: specific and visual — what the camera sees, lighting, props, background. Never vague ("lifestyle shot"). Be specific ("Overhead flat-lay on white marble surface, three bottles arranged in triangle, morning light from upper left").
- `text_overlays`: array of exact strings that appear in the image. Pull pricing, discount %, offer copy verbatim from the product page. Never invent numbers.
- `headline`: ≤ 8 words
- `caption`: 1–2 sentences for the post
- `variation_axis`: exactly one thing that changes between var_01 and var_02 (e.g., "Camera angle: overhead (var_01) vs 45-degree (var_02)", "Overlay color: white text (var_01) vs yellow text (var_02)")
- `aspect_ratio`: "1:1" (square feed), "9:16" (stories/reels), or "4:5" (portrait feed)

Save all briefs as a JSON array to `$RUN_DIR/briefs.json`.

---

### STEP 7 — Generate images with Gemini

The API helper lives at: `~/.claude/skills/static-remix/scripts/gemini-image-ref.sh`

For each concept × variation (concept_01_var_01, concept_01_var_02, concept_02_var_01, …):

**Build the generation prompt:**
```
[FRAMEWORK: {framework}]
Create a high-quality marketing static ad image.

SCENE: {scene_description}

TEXT OVERLAYS (render exactly as written):
{text_overlays joined with newlines}

HEADLINE: {headline}

PRODUCT VISUAL REFERENCE:
{full contents of $RUN_DIR/product_visual_brief.txt}

VARIATION NOTE: {which variation axis value applies to this var}

Style: Professional product advertising photography. Feature the product
prominently. Match the brand color palette exactly as described above.
High contrast, clean composition, thumb-stopping visual hierarchy.
```

**Run the helper:**
```bash
~/.claude/skills/static-remix/scripts/gemini-image-ref.sh \
  "$PROMPT" \
  "{aspect_ratio}" \
  "$RUN_DIR/production/concept_NN_var_MM.png" \
  "$RUN_DIR/product_photo.jpg"
```

Replace `NN` and `MM` with zero-padded concept and variation numbers.

**Rules:**
- Run sequentially (not in parallel) to avoid rate limits.
- Always pass the product photo as the 4th argument — this is what keeps brand visuals consistent.
- If a call fails with HTTP 500, log it to `$RUN_DIR/generation_log.txt` and continue. Retry all failed calls at the very end.
- Log every call's outcome (success / error + status) to `$RUN_DIR/generation_log.txt`.

---

### STEP 8 — Write report

Write `$RUN_DIR/report.txt` with these sections:

```
=== STATIC-REMIX RUN REPORT ===
Date: <date>
PDF source: <path>
Run folder: <RUN_DIR>
Images produced: <N> / <total_images>

=== TOP 3 CONCEPTS TO TEST FIRST ===
1. concept_NN — "<headline>" — <one-line reason it should test well>
2. concept_NN — "<headline>" — <one-line reason>
3. concept_NN — "<headline>" — <one-line reason>

=== TESTING PLAYBOOK ===
Budget per creative: $25–50 for first 72 hours (adjust to your CPM)
Kill criteria:
  - CPM > $15 after 1,000 impressions with no purchases: kill
  - CTR < 0.8% after 2,000 impressions: kill
  - Hook rate (3-sec view / impression) < 20%: kill
Scaling winners:
  - If ROAS > 2× and CPM stable at day 3: increase budget 20%/day
  - Duplicate winning ad set into new campaign with 2× budget
  - Test winning concept with new variation axis (headline swap)

=== PER-CONCEPT DETAILS ===
[For each concept:]
concept_NN
  Framework:      <name>
  Headline:       <text>
  Caption:        <text>
  Variation axis: <description>
  Files:          production/concept_NN_var_01.png
                  production/concept_NN_var_02.png
```

---

### STEP 9 — Final chat summary

End with a short chat message (do NOT dump the full report). Include exactly:
1. Run folder path
2. Number of images produced
3. Top 3 concept IDs with their headlines, one line each

Example:
```
Run complete: ~/.claude/skills/static-remix/runs/20260429-1430/
Images produced: 20/20

Top 3 to test first:
  concept_03 — "They charge $80. Ours is $29."
  concept_07 — "90 days or your money back"
  concept_01 — "Before: tired. After: actually sleeping."

Full details in report.txt.
```

---

## Reference: Gemini helper usage

```bash
# Square feed image with product photo reference
~/.claude/skills/static-remix/scripts/gemini-image-ref.sh \
  "prompt text here" \
  "1:1" \
  "/path/to/output.png" \
  "/path/to/product_photo.jpg"

# Without reference image (omit 4th arg)
~/.claude/skills/static-remix/scripts/gemini-image-ref.sh \
  "prompt text here" \
  "9:16" \
  "/path/to/output.png"
```

Valid aspect ratios: `1:1`, `9:16`, `16:9`, `4:3`, `3:4`, `4:5`
