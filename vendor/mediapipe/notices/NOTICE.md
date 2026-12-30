# MediaPipe Selfie Multiclass

Model author Adel Ahmadyan, Google. Model card dated May 10, 2023. Licensed under the Apache License, Version 2.0. See the accompanying LICENSE-2.0.txt.

Original [model card](https://storage.googleapis.com/mediapipe-assets/Model%20Card%20Multiclass%20Segmentation.pdf) and [float32 v1 model](https://storage.googleapis.com/mediapipe-models/image_segmenter/selfie_multiclass_256x256/float32/1/selfie_multiclass_256x256.tflite). SHA-256 of the original file is c6748b1253a99067ef71f7e26ca71096cd449baefa8f101900ea23016507e0e0.

Modified for SpektraLab on 2026-12-29. Converted the LiteRT graph and its weights to a float32 Core ML program, adapted tensor layout and padding, named the input rgb and the output scores, and compiled it with the Apple Core ML compiler. No retraining. Face selection in individual photographs uses Apple Vision landmarks, a local crop around each candidate and the margin between the face class and the other classes. For a sufficiently isolated person, SpektraLab also uses the hair and body skin scores (classes 1 and 2). Finer facial features use local landmark geometry and image evidence. They are not additional output classes of this model. No identity recognition or indexing.

Selections can include non-face pixels or miss visible areas. Inspect the mask, especially with occlusions, side views, low light or small faces. The mask can be edited with a brush.
