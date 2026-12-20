# Walk back over submission records and any other context the caller retains.
def prompt_start($index; preceding):
  if $index > 1 and (.[$index - 1] | .submission == true or preceding)
  then prompt_start($index - 1; preceding) else $index end;
