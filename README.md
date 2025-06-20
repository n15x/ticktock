# ticktock

twap + tick movement for v4 pools.

a small hook with a fixed 16-observation ring per pool.

it records initialization and swaps, coalesces same-block activity,
and returns mean ticks plus the largest observed tick movement.

## test

```sh
forge test
```

## warning

experimental software. not audited. do not use in production without a review.
