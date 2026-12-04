(ns recipes-edit.model
  (:require [clojure.string :as str]))

(def known-units
  #{"el" "tl" "ml" "l" "g" "kg" "prise" "stück" "pck" "dose" "bund" "zehe" "zehen"})

(def blank-ingredient
  {:amount "" :unit "" :name "" :optional false})

(defn blank-ingredient? [{:keys [amount unit name optional]}]
  (and (every? str/blank? [amount unit name])
       (not optional)))

(defn normalize-ingredients [ingredients]
  (conj (vec (remove blank-ingredient? ingredients)) blank-ingredient))

(defn saved-form [form]
  (update form :ingredients #(normalize-ingredients (remove (comp str/blank? :name) %))))

(defn normalize-inspirations [inspirations]
  (conj (vec (remove str/blank? inspirations)) ""))

(defn blank-form []
  {:name ""
   :method ""
   :inspirations (normalize-inspirations [])
   :ingredients (normalize-ingredients [])})

(defn recipe->form [recipe]
  {:name (:name recipe)
   :method (or (:method recipe) "")
   :inspirations (normalize-inspirations (map :url (or (:inspirations recipe) [])))
   :ingredients (normalize-ingredients
                 (map #(merge blank-ingredient %)
                      (or (:ingredients recipe) [])))})

(defn- split-fused-amount-unit [word]
  (when-let [[_ amount unit] (re-matches #"([0-9.,/]+)(.+)" word)]
    (when (contains? known-units (str/lower-case unit))
      [amount unit])))

(defn parse-amount-unit [text]
  (let [words (str/split (str/trim text) #"\s+")
        optional? (some #(= "optional" (str/lower-case %)) words)
        words (->> words
                   (remove #(= "optional" (str/lower-case %)))
                   (mapcat #(or (split-fused-amount-unit %) [%]))
                   vec)]
    (cond
      (empty? words) ["" "" (boolean optional?)]
      (= 1 (count words)) (if (re-find #"\d" (first words))
                            [(first words) "" (boolean optional?)]
                            ["" (first words) (boolean optional?)])
      :else [(str/join " " (butlast words)) (last words) (boolean optional?)])))

(defn format-amount-unit [{:keys [amount unit optional]}]
  (str/join " " (cond-> []
                  (seq amount) (conj amount)
                  (seq unit) (conj unit)
                  optional (conj "optional"))))

(defn form->input
  ([form]
   (form->input form {:inspirations-online true}))
  ([{:keys [name method inspirations ingredients]} {:keys [inspirations-online]}]
   (cond-> {:name name
            :method (when (seq method) method)
            :ingredients (->> ingredients
                              (remove #(str/blank? (:name %)))
                              (mapv (fn [{:keys [amount unit name optional]}]
                                      (cond-> {:name name :optional optional}
                                        (seq amount) (assoc :amount amount)
                                        (seq unit) (assoc :unit unit)))))}
     inspirations-online (assoc :inspirations (vec (remove empty? inspirations))))))

(defn- normalize-form-for-comparison [form]
  {:name (:name form)
   :method (:method form)
   :ingredients (->> (:ingredients form)
                     (remove blank-ingredient?)
                     (mapv (fn [ingredient]
                             (-> (select-keys ingredient [:name :amount :unit :optional])
                                 (update :amount #(or % ""))
                                 (update :unit #(or % ""))
                                 (update :optional boolean)))))
   :inspirations (vec (remove str/blank? (:inspirations form)))})

(defn dirty?
  "Check if form differs meaningfully from baseline.
   Ignores auto-added blank rows and trailing blanks."
  [form baseline]
  (not= (normalize-form-for-comparison form)
        (normalize-form-for-comparison baseline)))

(defn- validation-entries [{:keys [extensions]}]
  (when (= "schema-validation-failed" (:code extensions))
    (seq (:errors extensions))))

(defn- entry-message [entry fallback]
  (if (and (map? entry) (string? (:pointer entry)) (string? (:detail entry)))
    (str (:pointer entry) ": " (:detail entry))
    fallback))

(defn- error-messages [error exclude-name?]
  (if-let [entries (validation-entries error)]
    (keep (fn [entry]
            (when-not (and exclude-name? (= "/name" (:pointer entry)))
              (entry-message entry (:message error))))
          entries)
    [(:message error)]))

(defn name-validation-error? [error]
  (boolean (some #(= "/name" (:pointer %)) (validation-entries error))))

(defn error-message [errors]
  (str/join "; " (keep identity (mapcat #(error-messages % false) errors))))

(defn other-validation-message [errors]
  (let [messages (keep identity (mapcat #(error-messages % true) errors))]
    (when (seq messages)
      (str/join "; " messages))))
