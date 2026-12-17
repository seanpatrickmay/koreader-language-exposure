"""Read-ahead selection, independent of rendered screen-page numbers."""
import math
from .pack import tokens

def reading_window(plan, snapshot, count=6, behind=1):
    if not 1 <= count <= 40:
        raise ValueError("Invalid read-ahead window size")
    words = plan["words"]
    excerpt = tokens(snapshot.get("excerpt", ""))[:48]
    hint = snapshot.get("percent", 0)
    if not isinstance(hint, (int,float)) or not math.isfinite(hint) or not 0 <= hint <= 1:
        hint = 0
    position = round(hint * max(0,len(words)-1))
    method = "percentage estimate for preparation only"
    if len(excerpt) >= 8:
        matches = [i for i in range(len(words)-len(excerpt)+1)
                   if words[i:i+len(excerpt)] == excerpt]
        if len(matches) == 1:
            position, method = matches[0], "exact visible text"
        elif matches:
            nearby = [i for i in matches if abs(i-position) < 1200]
            if len(nearby) == 1:
                position, method = nearby[0], "visible text near reading position"
    number = next((c["number"] for c in plan["chunks"] if c["start"] <= position < c["stop"]),len(plan["chunks"])-1)
    start = max(0,number-behind)
    return {"passages": list(range(start,min(len(plan["chunks"]),max(start+count,number+1)))),
            "current_passage":number,"source_word":position,"method":method}
