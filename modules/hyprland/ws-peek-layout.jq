$mon.reserved as [$l, $t, $r, $b]
| (if $mon.transform % 2 == 1 then [$mon.height, $mon.width] else [$mon.width, $mon.height] end
   | map(. / $mon.scale)) as [$w, $h]
| $mon.activeWorkspace.id as $ws
| [ .[] | select(.mapped and (.hidden | not) and .workspace.id > 0)
        | select(if $mode == "map" then .monitor == $mon.id else .workspace.id == $ws end) ]
| group_by(.workspace.id)
| map({ id: .[0].workspace.id, active: (.[0].workspace.id == $ws),
        wins: (sort_by(.floating) | map({
          addr: .address, class, focused: (.focusHistoryID == 0), floating,
          x: (.at[0] - $mon.x - $l), y: (.at[1] - $mon.y - $t), w: .size[0], h: .size[1] })) })
| if length == 0 then empty
  else { mode: $mode, view: { w: ($w - $l - $r), h: ($h - $t - $b) }, ws: . } end
