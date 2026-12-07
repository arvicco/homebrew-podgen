# frozen_string_literal: true

# Turns a story-boundary marking into a cut (P26-1). Pure: no IO.
#
# lines:   [{ index:, text:, start:, end: }] — times of SPOKEN words only
#          (Transcription::SpokenLines), so music-only stretches are pause.
# marking: { first:, last:, labels: { index => "soft" | "hard" }, ... }
#          (StoryBoundaryAgent#mark); a line outside the tale with no
#          label counts as hard.
#
# Pause rule, per edge. The pause at a candidate edge line is the silence
# between it and the next spoken line outward; the file's start/end is an
# unlimited pause. A pause >= min_pause: cut there. Otherwise move the
# edge outward one line at a time across SOFT lines only, stopping at the
# first adequate pause; never onto a hard line, never inward. With no
# adequate pause in reach the edge returns to the tale's edge with
# fade: true, cut in whatever silence exists there.
# Cut placement: start = first kept word start - min(lead, pause/2), >= 0;
# end = last kept word end + min(tail, pause/2), <= duration.
module TrimPlanner
  MIN_PAUSE = 0.6
  LEAD = 0.3
  TAIL = 0.5
  # Float slack so a pause measured as 0.59999… still meets 0.6.
  EPSILON = 1e-9

  module_function

  # => { skip:, cut_point:, kept: { first:, last: },
  #      start: { line:, pause:, moved:, fade:, reason: },
  #      end:   { line:, pause:, moved:, fade:, reason: } }
  # pause is the measured silence (seconds) at the chosen edge; at the
  # file's start/end it is the silence to the file boundary.
  def plan(lines:, marking:, duration:, min_pause: MIN_PAUSE, lead: LEAD, tail: TAIL)
    first = marking[:first]
    last = marking[:last]
    unless lines.any? && first.is_a?(Integer) && last.is_a?(Integer) && first.between?(0, last) && last < lines.length
      raise ArgumentError, "marking #{first.inspect}..#{last.inspect} does not fit #{lines.length} lines"
    end

    labels = marking[:labels] || {}
    start_edge = edge(lines, first, -1, labels, min_pause, duration.to_f)
    end_edge = edge(lines, last, 1, labels, min_pause, duration.to_f)

    start_line = lines[start_edge[:line]]
    end_line = lines[end_edge[:line]]
    skip = [start_line[:start] - [lead, start_edge[:room] / 2.0].min, 0.0].max
    cut_point = [end_line[:end] + [tail, end_edge[:room] / 2.0].min, duration.to_f].min

    {skip: skip.round(3), cut_point: cut_point.round(3),
     kept: {first: start_edge[:line], last: end_edge[:line]},
     start: start_edge.except(:room), end: end_edge.except(:room)}
  end

  # Several independent markings of the same lines → one marking plus
  # per-edge agreement (nil with a single marking). The first marking is
  # the base; at an edge where another marking names a line further out,
  # the outermost is used only when every line in between is labelled soft
  # by the first marking, else the first marking's edge stands.
  # => { marking:, agree: { start:, end: } }
  def reconcile(markings)
    base = markings.first
    return {marking: base, agree: {start: nil, end: nil}} if markings.length < 2

    labels = base[:labels] || {}
    outer_first = markings.map { it[:first] }.min
    outer_last = markings.map { it[:last] }.max
    first = ((outer_first...base[:first]).all? { labels[it] == "soft" }) ? outer_first : base[:first]
    last = (((base[:last] + 1)..outer_last).all? { labels[it] == "soft" }) ? outer_last : base[:last]

    merged = base.merge(first: first, last: last, labels: labels.reject { |i, _| i.between?(first, last) })
    {marking: merged,
     agree: {start: markings.all? { it[:first] == base[:first] }, end: markings.all? { it[:last] == base[:last] }}}
  end

  # dir -1: start edge (outward = earlier lines); +1: end edge.
  def edge(lines, tale_edge, dir, labels, min_pause, duration)
    pos = tale_edge
    loop do
      pause, room, boundary = pause_at(lines, pos, dir, duration)
      if boundary || pause + EPSILON >= min_pause
        moved = (pos - tale_edge).abs
        side = dir.negative? ? "start" : "end"
        target = boundary ? "the file #{side}" : "a pause"
        reason = moved.zero? ? "#{target} at the tale's edge" : "moved across #{moved} soft line(s) to #{target}"
        return {line: pos, pause: pause.round(3), moved: moved, fade: false, reason: reason, room: room}
      end

      outward = pos + dir
      next pos = outward if labels[outward] == "soft"

      # The outward line is hard (or unlabelled): the soft lines crossed so
      # far are dropped too, and the cut goes back to the tale's edge.
      crossed = (pos - tale_edge).abs
      pause, room, = pause_at(lines, tale_edge, dir, duration)
      why = crossed.zero? ? "line #{outward} is hard" : "#{crossed} soft line(s), then line #{outward} is hard"
      return {line: tale_edge, pause: pause.round(3), moved: 0, fade: true,
              reason: "no pause within reach (#{why}); fade at the tale's edge", room: room}
    end
  end

  # [pause, room for the cut, file boundary?] outward of line +pos+.
  def pause_at(lines, pos, dir, duration)
    line = lines[pos]
    neighbour = lines[pos + dir] if (pos + dir).between?(0, lines.length - 1)
    if neighbour.nil?
      gap = dir.negative? ? line[:start] : duration - line[:end]
      return [[gap, 0.0].max, Float::INFINITY, true]
    end

    gap = dir.negative? ? line[:start] - neighbour[:end] : neighbour[:start] - line[:end]
    gap = [gap, 0.0].max
    [gap, gap, false]
  end
  private_class_method :edge, :pause_at
end
