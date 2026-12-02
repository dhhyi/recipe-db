export const tagCategories = [
  { id: "cuisine", name: "Küche", color: "#93c5fd" },
  { id: "dietary-style", name: "Ernährungsweise", color: "#86efac" },
  { id: "course", name: "Gang", color: "#d8b4fe" },
  { id: "other", name: "Sonstiges", color: "#9ca3af" },
];

export function tagCategory(id) {
  return tagCategories.find((category) => category.id === id);
}
