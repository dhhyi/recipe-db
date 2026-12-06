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

(defn normalize-inspirations [inspirations]
  (conj (vec (remove str/blank? inspirations)) ""))

(defn edit-inspiration [inspirations index value]
  (let [rows (assoc inspirations index value)
        rows (loop [rows rows]
               (if (and (> (count rows) 1)
                        (< index (dec (count rows)))
                        (str/blank? (peek rows))
                        (str/blank? (nth rows (- (count rows) 2))))
                 (recur (pop rows))
                 rows))]
    (if (str/blank? (peek rows)) rows (conj rows ""))))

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

(defn submitted-ingredient-indexes [ingredients]
  (->> ingredients
       (keep-indexed (fn [index ingredient]
                       (when-not (blank-ingredient? ingredient) index)))
       vec))

(defn form->input
  ([form]
   (form->input form {:inspirations-online true}))
  ([{:keys [name method inspirations ingredients]} {:keys [inspirations-online]}]
   (cond-> {:name name
            :method (when (seq method) method)
            :ingredients (->> ingredients
                              (remove blank-ingredient?)
                              (mapv (fn [{:keys [amount unit name optional]}]
                                      (cond-> {:name name :optional optional}
                                        (seq amount) (assoc :amount amount)
                                        (seq unit) (assoc :unit unit)))))}
     inspirations-online (assoc :inspirations (vec (remove str/blank? inspirations))))))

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
  (seq (:errors extensions)))

(defn- value-pointer? [entry pointer]
  (and (= "value" (:argumentName entry)) (= pointer (:pointer entry))))

(defn- entry-message [entry fallback]
  (if (and (map? entry) (string? (:detail entry)))
    (let [location (or (not-empty (:pointer entry)) (:argumentName entry)
                       (:formParameter entry) (:queryParameter entry))]
      (if (and (string? location) (not (empty? location)))
        (str location ": " (:detail entry))
        (:detail entry)))
    fallback))

(defn- error-messages [error exclude-name?]
  (if-let [entries (validation-entries error)]
    (keep (fn [entry]
            (when-not (and exclude-name? (value-pointer? entry "/name"))
              (entry-message entry (:message error))))
          entries)
    [(:message error)]))

(defn name-validation-error? [error]
  (boolean (some #(value-pointer? % "/name") (validation-entries error))))

(defn name-validation-details [errors]
  (keep (fn [entry]
          (when (value-pointer? entry "/name") (:detail entry)))
        (mapcat #(or (validation-entries %) []) errors)))

(defn- pointer-index [s]
  #?(:clj (Double/parseDouble s) :cljs (js/Number s)))

(defn inspiration-validation-errors [errors inspirations]
  (let [rows (->> inspirations
                  (keep-indexed (fn [index value]
                                  (when-not (str/blank? value) index)))
                  vec)]
    (reduce (fn [result entry]
              (if-let [[_ index] (and (map? entry)
                                      (= "value" (:argumentName entry))
                                      (string? (:pointer entry))
                                      (string? (:detail entry))
                                      (re-matches #"/inspirations/(0|[1-9][0-9]*)" (:pointer entry)))]
                (let [submitted-index (pointer-index index)
                      row (when (< submitted-index (count rows)) (get rows (int submitted-index)))]
                  (if (some? row)
                    (update result row (fnil conj []) (:detail entry))
                    result))
                result))
            {}
            (mapcat #(or (validation-entries %) []) errors))))

(defn error-message [errors]
  (str/join "; " (keep identity (mapcat #(error-messages % false) errors))))

(defn other-validation-message [errors]
  (let [messages (keep identity (mapcat #(error-messages % true) errors))]
    (when (seq messages)
      (str/join "; " messages))))

(defn remaining-validation-message [errors inspirations]
  (let [rows (count (remove str/blank? inspirations))
        messages (mapcat
                  (fn [error]
                    (if-let [entries (validation-entries error)]
                      (keep (fn [entry]
                              (let [match (and (map? entry)
                                               (= "value" (:argumentName entry))
                                               (string? (:pointer entry))
                                               (string? (:detail entry))
                                               (re-matches #"/inspirations/(0|[1-9][0-9]*)" (:pointer entry)))]
                                (when-not (or (value-pointer? entry "/name")
                                              (and match (< (pointer-index (second match)) rows)))
                                  (entry-message entry (:message error)))))
                            entries)
                      [(:message error)]))
                  errors)
        messages (keep identity messages)]
    (when (seq messages) (str/join "; " messages))))

(defn ingredient-validation-feedback [errors ingredients submitted-indexes & [inspirations]]
  (let [result
        (reduce
         (fn [result error]
           (if-let [entries (validation-entries error)]
             (reduce
              (fn [result entry]
                (let [[_ index field] (when (and (= "value" (:argumentName entry))
                                                  (string? (:pointer entry)))
                                        (re-matches #"/ingredients/(0|[1-9][0-9]*)/(name|amount|unit)"
                                                    (:pointer entry)))
                      submitted-index (when index
                                        #?(:cljs (js/Number index)
                                           :clj (parse-long index)))
                      row (when (and submitted-index (< submitted-index (count submitted-indexes)))
                            (nth submitted-indexes submitted-index))
                      control (if (= field "name") :name :amount-unit)
                      inspiration (when (and (= "value" (:argumentName entry))
                                             (string? (:pointer entry))
                                             (string? (:detail entry)))
                                    (re-matches #"/inspirations/(0|[1-9][0-9]*)" (:pointer entry)))]
                  (cond
                    (value-pointer? entry "/name") result
                    (and inspiration
                         (< (pointer-index (second inspiration))
                            (count (remove str/blank? inspirations)))) result
                    (and (some? row) (string? (:detail entry)))
                    (update-in result [:ingredient-errors row control] (fnil conj [])
                               (if (and (= field "name")
                                        (str/blank? (:name (nth ingredients row))))
                                 (str "Zutat darf nicht leer sein. " (:detail entry))
                                 (:detail entry)))
                    :else (update result :messages conj (entry-message entry (:message error))))))
              result entries)
             (update result :messages conj (:message error))))
         {:ingredient-errors {} :messages []} errors)
        messages (keep identity (:messages result))]
    {:ingredient-errors (:ingredient-errors result)
     :message (when (seq messages) (str/join "; " messages))}))
