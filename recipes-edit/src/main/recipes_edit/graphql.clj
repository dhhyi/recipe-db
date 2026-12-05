(ns recipes-edit.graphql
  (:require [clojure.string :as str])
  (:import [graphql Scalars]
           [graphql.language AstPrinter Document FragmentDefinition FragmentSpread Node OperationDefinition]
           [graphql.parser Parser]
           [graphql.schema GraphQLScalarType]
           [graphql.schema.idl RuntimeWiring SchemaGenerator SchemaParser]
           [graphql.validation Validator]
           [java.util Locale]))

(defn- scalar [name]
  (-> (GraphQLScalarType/newScalar)
      (.name name)
      (.coercing (.getCoercing Scalars/GraphQLString))
      (.build)))

(defn- schema [schema-source]
  (let [registry (.parse (SchemaParser.) schema-source)
        wiring (-> (RuntimeWiring/newRuntimeWiring)
                   (.scalar (scalar "Upload"))
                   (.scalar (scalar "JSON"))
                   (.build))]
    (.makeExecutableSchema (SchemaGenerator.) registry wiring)))

(defn validate-operations! [schema-source operations-source]
  (let [document (.parseDocument (Parser.) operations-source)
        errors (.validateDocument (Validator.)
                                  (schema schema-source)
                                  document
                                  (Locale/getDefault))]
    (when (seq errors)
      (throw (ex-info (str "Invalid GraphQL operations:\n"
                           (str/join "\n" (map str errors)))
                      {:errors errors})))
    document))

(defn operation-source [operation-name]
  (let [document (validate-operations! (slurp "recipe-db.graphqls")
                                       (slurp "operations.graphql"))
        fragments (into {} (keep #(when (instance? FragmentDefinition %)
                                    [(.getName ^FragmentDefinition %) %]))
                        (.getDefinitions document))]
    (if-let [operation (some #(when (and (instance? OperationDefinition %)
                                         (= operation-name (.getName ^OperationDefinition %)))
                                %)
                             (.getDefinitions document))]
      (loop [pending [operation]
             included #{}]
        (if-let [node (first pending)]
          (let [names (->> (tree-seq #(instance? Node %) #(.getChildren ^Node %) node)
                           (filter #(instance? FragmentSpread %))
                           (map #(.getName ^FragmentSpread %))
                           (remove included)
                           distinct)]
            (recur (concat (rest pending) (map fragments names))
                   (into included names)))
          (-> (Document/newDocument)
              (.definitions (into [operation]
                                  (filter #(and (instance? FragmentDefinition %)
                                                (contains? included (.getName ^FragmentDefinition %))))
                                  (.getDefinitions document)))
              .build
              AstPrinter/printAst)))
      (throw (ex-info (str "GraphQL operation not found: " operation-name)
                      {:operation-name operation-name})))))

(defmacro operation [operation-name]
  (operation-source operation-name))
