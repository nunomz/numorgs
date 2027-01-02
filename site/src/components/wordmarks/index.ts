// Custom wordmarks, keyed by game slug. Games not listed here use the Default wordmark.
import EscapeCarPark from './EscapeCarPark.astro';
import FrostedCakeSort from './FrostedCakeSort.astro';

export const wordmarks: Record<string, typeof FrostedCakeSort> = {
  'escape-car-park': EscapeCarPark,
  'frosted-cake-sort': FrostedCakeSort,
};
