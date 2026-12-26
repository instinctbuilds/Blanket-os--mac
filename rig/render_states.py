#!/usr/bin/env python3
"""Draw the app's bottom bar for a state, from the app's own strings and geometry.

NOT A SCREENSHOT. This draws the bar the app draws - the same rects as main.m, the same sentences as
BOAgentLink.m, read out of the sources at run time - so a person can see the wording, the placement
and the hierarchy without a Mac. The guest's frame above the bar is left empty on purpose: on a Mac
that area is whatever the guest last drew, and nothing here can draw that.

    render_states.py <out-dir> [attached|os-stopped|all]
"""
import os
import re
import sys

from PIL import Image, ImageDraw, ImageFont

HERE = os.path.dirname(os.path.abspath(__file__))
APP = os.path.dirname(HERE)
SANS = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"
MONO = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"

W, H = 1024, 640          # the window's content rect, main.m
BAR = 56                  # the strip the controls sit in


def sentences():
    src = open(os.path.join(APP, "Sources", "BOAgentLink.m"), encoding="utf-8").read()
    body = src.split("- (NSString *)stateSentence", 1)[1].split("@end", 1)[0]
    out = {}
    for m in re.finditer(r"case BOAgentState(\w+):(.*?)(?=case BOAgentState|\Z)", body, re.S):
        lit = re.search(r'@"([^"]*)"', m.group(2))
        if lit:
            out[m.group(1)] = lit.group(1)
    return out


def draw(state_sentence, button_title, image_line, caption, path):
    s = 2
    img = Image.new("RGB", (W * s, H * s), (8, 8, 10))
    d = ImageDraw.Draw(img)

    def f(px):
        return ImageFont.truetype(SANS, px * s)

    # the guest's frame: what the OS drew, which nothing here can draw
    d.rectangle([0, 0, W * s, (H - BAR) * s], fill=(12, 14, 18))
    d.text((24 * s, 20 * s), caption, font=f(11), fill=(150, 150, 160))

    def button(x, y, w, h, title):
        d.rounded_rectangle([x * s, y * s, (x + w) * s, (y + h) * s], radius=6 * s,
                            fill=(230, 230, 234), outline=(160, 160, 165), width=s)
        fnt = f(13)
        tw = d.textlength(title, font=fnt)
        d.text((x * s + (w * s - tw) / 2, y * s + (h * s - 16 * s) / 2), title, font=fnt,
               fill=(20, 20, 22))

    def top(y_from_bottom, h):
        return H * s - (y_from_bottom + h) * s

    # statusLabel (10,14,914,16) - which image is running
    d.text((10 * s, top(14, 16) + s), image_line, font=f(11), fill=(255, 255, 255))
    # agentLabel (10,32,774,16) - the listener's own answer
    d.text((10 * s, top(32, 16) + s), state_sentence, font=f(11), fill=(184, 184, 190))
    # agentButton (780,10,142,24), updateButton (932,10,82,24)
    button(780, 10, 142, 24, button_title)
    button(932, 10, 82, 24, "Update")
    img.save(path)
    return img.size


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else "/downloads"
    which = sys.argv[2] if len(sys.argv) > 2 else "all"
    sen = sentences()
    made = []
    if which in ("attached", "all"):
        made.append((os.path.join(out, "state-attached.png"), draw(
            sen["Attached"].replace("%@", "Claude Code"), "End the Connection",
            "image a9bccadc851f installed earlier",
            "rendering of the window's bottom bar - the app's own strings and geometry, not a screenshot",
            os.path.join(out, "state-attached.png"))))
    if which in ("os-stopped", "all"):
        made.append((os.path.join(out, "state-os-stopped.png"), draw(
            sen["OSGone"], "End the Connection",
            "image a9bccadc851f installed earlier",
            "rendering of the window's bottom bar - the app's own strings and geometry, not a screenshot",
            os.path.join(out, "state-os-stopped.png"))))
    for path, size in made:
        print("%s %s" % (path, size))
    print("sentences used: %r" % ([sen[k] for k in ("Attached", "OSGone")],))


if __name__ == "__main__":
    main()
