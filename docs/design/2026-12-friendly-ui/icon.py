"""Inline SVG for the MacGet app icon: 'c' current (verbatim geometry from macget-icon.svg), 'r' refined, 's' refined small-size cut."""

def icon(kind, size, shadow=None):
    if shadow is None:
        shadow = size >= 100
    p = "mg" + kind
    if kind == "c":
        defs = (f'<linearGradient id="{p}bg" x1="512" y1="0" x2="512" y2="1024" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#747883"></stop><stop offset="0.55" stop-color="#3A404E"></stop><stop offset="1" stop-color="#232836"></stop></linearGradient>'
                f'<radialGradient id="{p}gl" cx="512" cy="-100" r="780" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#E2D8C7" stop-opacity="0.40"></stop><stop offset="0.6" stop-color="#E2D8C7" stop-opacity="0.06"></stop><stop offset="1" stop-color="#E2D8C7" stop-opacity="0"></stop></radialGradient>'
                f'<radialGradient id="{p}hz" cx="870" cy="-200" r="760" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#A19D98" stop-opacity="0.38"></stop><stop offset="1" stop-color="#A19D98" stop-opacity="0"></stop></radialGradient>'
                f'<linearGradient id="{p}w" x1="512" y1="220" x2="512" y2="860" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#F9F6F0"></stop><stop offset="1" stop-color="#EEE8DE"></stop></linearGradient>')
        arrow = (f'<rect x="320" y="280" width="96" height="340" rx="48" fill="url(#{p}w)"></rect><rect x="464" y="230" width="96" height="390" rx="48" fill="url(#{p}w)"></rect>'
                 f'<rect x="608" y="310" width="96" height="310" rx="48" fill="url(#{p}w)"></rect><path d="M 220 570 L 804 570 L 540 848 Q 512 876 484 848 Z" fill="url(#{p}w)"></path>')
        rim = '<rect x="0.5" y="0.5" width="1023" height="1023" rx="229.5" fill="none" stroke="#A19D98" stroke-opacity="0.45" stroke-width="1"></rect>'
    else:
        defs = (f'<linearGradient id="{p}bg" x1="512" y1="0" x2="512" y2="1024" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#3a3a43"></stop><stop offset="0.55" stop-color="#1e1e23"></stop><stop offset="1" stop-color="#1a1a1f"></stop></linearGradient>'
                f'<radialGradient id="{p}gl" cx="512" cy="-100" r="780" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#f3f2ee" stop-opacity="0.30"></stop><stop offset="0.6" stop-color="#f3f2ee" stop-opacity="0.04"></stop><stop offset="1" stop-color="#f3f2ee" stop-opacity="0"></stop></radialGradient>'
                f'<radialGradient id="{p}hz" cx="900" cy="-120" r="700" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#2440e6" stop-opacity="0.58"></stop><stop offset="1" stop-color="#2440e6" stop-opacity="0"></stop></radialGradient>'
                f'<linearGradient id="{p}w" x1="512" y1="216" x2="512" y2="862" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#ffffff"></stop><stop offset="1" stop-color="#ecebe6"></stop></linearGradient>'
                f'<linearGradient id="{p}b" x1="512" y1="216" x2="512" y2="606" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#8fa2ff"></stop><stop offset="0.8" stop-color="#f6f5f2"></stop></linearGradient>')
        if kind == "r":
            xs, w = (320, 464, 608), 96
        else:
            xs, w = (282, 458, 634), 108
        arrow = (f'<rect x="{xs[0]}" y="266" width="{w}" height="340" rx="{w // 2}" fill="url(#{p}w)"></rect><rect x="{xs[1]}" y="216" width="{w}" height="390" rx="{w // 2}" fill="url(#{p}b)"></rect>'
                 f'<rect x="{xs[2]}" y="296" width="{w}" height="310" rx="{w // 2}" fill="url(#{p}w)"></rect>'
                 f'<path d="M 250 556 L 774 556 Q 804 556 783.3 577.7 L 540 834 Q 512 862 484 834 L 240.7 577.7 Q 220 556 250 556 Z" fill="url(#{p}w)"></path>')
        rim = '<rect x="1" y="1" width="1022" height="1022" rx="229" fill="none" stroke="#ffffff" stroke-opacity="0.22" stroke-width="2"></rect>'
    defs += f'<clipPath id="{p}cl"><rect width="1024" height="1024" rx="230"></rect></clipPath>'
    if shadow:
        defs += (f'<filter id="{p}sh" x="-10%" y="-10%" width="120%" height="125%"><feGaussianBlur in="SourceAlpha" stdDeviation="10"></feGaussianBlur><feOffset dx="0" dy="8"></feOffset>'
                 f'<feComponentTransfer><feFuncA type="linear" slope="0.3"></feFuncA></feComponentTransfer><feMerge><feMergeNode></feMergeNode><feMergeNode in="SourceGraphic"></feMergeNode></feMerge></filter>')
        arrow = f'<g filter="url(#{p}sh)">{arrow}</g>'
    return (f'<svg width="{size}" height="{size}" viewBox="0 0 1024 1024" aria-hidden="true" style="flex: none; display: block"><defs>{defs}</defs>'
            f'<g clip-path="url(#{p}cl)"><rect width="1024" height="1024" fill="url(#{p}bg)"></rect><rect width="1024" height="1024" fill="url(#{p}gl)"></rect>'
            f'<rect width="1024" height="1024" fill="url(#{p}hz)"></rect>{arrow}</g>{rim}</svg>')


def refined(size):
    return icon("s" if size <= 40 else "r", size)
