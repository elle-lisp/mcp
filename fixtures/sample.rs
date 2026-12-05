// fixtures/sample.rs — the Rust file test-graph.lisp reads with the syn plugin.

pub struct Point {
    pub x: i64,
    pub y: i64,
}

pub fn origin() -> Point {
    Point { x: 0, y: 0 }
}

pub fn distance(p: &Point) -> i64 {
    p.x.abs() + p.y.abs()
}

pub fn far_from_origin(p: &Point) -> bool {
    distance(p) > distance(&origin())
}
