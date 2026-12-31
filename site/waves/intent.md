# Waves

Moves the seven lines on the landing page. The page draws them. This module only does the arithmetic.

The lines are rows 1 to 7 of a 9 by 512 grid of `f32` heights. Rows 0 and 8 stay at zero.

`step(tension, coupling)` advances the grid by one step:

1. Each point's velocity gains `tension` times the pull of its left and right neighbors, plus `coupling` times the pull of the points above and below. A neighbor's pull is its height minus the point's own height.
2. The velocity is multiplied by the damping value for its column.
3. After every velocity is updated, each height gains its velocity.

The page writes the damping row once. It is close to 1 across the screen and falls off in the columns past each edge, so waves leave instead of bouncing back.

| Memory | Contents |
|---|---|
| 0 | Heights, 9 rows of 512 |
| 18432 | Velocities, 9 rows of 512 |
| 36864 | Damping, 1 row of 512 |

`waves.hex` is the source. `public/index.html` carries the packed module as base64.
