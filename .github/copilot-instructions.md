# Review instructions

- Events, commands and value objects are value objects: `==`, `eql?` and `hash` compare the class and every
  attribute strictly (`EqualSupport`). Code may rely on that; don't suggest guarding against subclasses that override
  `==` with identity or partial equality.
