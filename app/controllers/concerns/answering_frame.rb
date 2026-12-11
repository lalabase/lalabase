# frozen_string_literal: true

# Which frame a display answers into: the frame that asked, from a closed list.
#
# A display with a frame of its own (the meeting's `meeting_display_frame`) also stands in
# frames of other pages: turbo-frame#ticket_display_frame of the activity page of a project
# and of the lane of both inboxes (Inbox::ObjectFrame). A link of the display that names its
# home frame and no frame_id (the refresh link of a summary being written, drawn by the
# request and by the summary's broadcast, which knows no frame) does not find that frame
# there; Turbo asks from the frame the link stands in, with that frame's id in the
# Turbo-Frame header. Answered for the home frame, the lane showed "Content missing".
#
# So the frame comes from the address (`frame_id`, which the display's own forms and links
# carry), else from the Turbo-Frame header, each only when it is one of the frames the
# controller names (`answering_frames`), else the home frame. Never a name the request made
# up: a frame id is written into the answer and into the display's links.
module AnsweringFrame
  private

  # The first of the two the controller knows, else the home frame (the first of the list).
  def answering_frame_id
    frames = answering_frames
    [params[:frame_id], request.headers['Turbo-Frame']].find { |id| id.is_a?(String) && frames.include?(id) } || frames.first
  end

  # The home frame first, then the frames of other pages the display is drawn in.
  def answering_frames
    raise NotImplementedError, "#{self.class.name} names the frames it answers into"
  end
end
