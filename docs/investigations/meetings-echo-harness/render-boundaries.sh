#!/bin/sh
set -e
mkdir -p .build/echo
render() { say -v "$2" -r 175 -o ".build/echo/$1.wav" --data-format=LEI16@16000 "$3"; }
render garden Samantha 'The garden gate is open. We can walk along the river.'
render map Samantha 'Please bring the blue map. We need it for the trail.'
render lights Samantha 'The lanterns are on the table. Bring them outside.'
render sure Samantha 'Of course.'
render agreed Samantha 'Agreed.'
render shortLocal Daniel 'Of course.'
render agreedLocal Daniel 'Agreed.'
say -v Daniel -r 165 -o .build/echo/local.wav --data-format=LEI16@16000 'Please bring the purple folder to my office tomorrow.'
