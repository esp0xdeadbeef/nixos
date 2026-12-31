require "fileinto";

# Trash-first arrival. Every new message delivered through LMTP is filed into
# Trash before the classifier sees it. The classifier promotes it to Inbox or a
# Sorted folder on the next run; nothing is expunged, so a false positive stays
# recoverable in Trash and can be moved back by the operator.
#
# This is purely a delivery-time mailbox choice. It never rejects, bounces,
# relays or auto-replies, so it cannot generate backscatter.
fileinto :create "Trash";
