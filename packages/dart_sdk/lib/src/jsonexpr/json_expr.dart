import 'operator.dart';
import 'expr_evaluator.dart';
import 'operators/and_combinator.dart';
import 'operators/equals_operator.dart';
import 'operators/greater_than_operator.dart';
import 'operators/greater_than_or_equal_operator.dart';
import 'operators/in_operator.dart';
import 'operators/less_than_operator.dart';
import 'operators/less_than_or_equal_operator.dart';
import 'operators/match_operator.dart';
import 'operators/not_operator.dart';
import 'operators/null_operator.dart';
import 'operators/or_combinator.dart';
import 'operators/semver_equals_operator.dart';
import 'operators/semver_greater_than_operator.dart';
import 'operators/semver_greater_than_or_equal_operator.dart';
import 'operators/semver_less_than_operator.dart';
import 'operators/semver_less_than_or_equal_operator.dart';
import 'operators/value_operator.dart';
import 'operators/var_operator.dart';

class JsonExpr {
  static final Map<String, Operator> _operators = {
    'and': AndCombinator(),
    'or': OrCombinator(),
    'value': ValueOperator(),
    'var': VarOperator(),
    'null': NullOperator(),
    'not': NotOperator(),
    'in': InOperator(),
    'contains': InOperator(),
    'match': MatchOperator(),
    'eq': EqualsOperator(),
    'gt': GreaterThanOperator(),
    'gte': GreaterThanOrEqualOperator(),
    'lt': LessThanOperator(),
    'lte': LessThanOrEqualOperator(),
    'semver_eq': SemverEqualsOperator(),
    'semver_gt': SemverGreaterThanOperator(),
    'semver_gte': SemverGreaterThanOrEqualOperator(),
    'semver_lt': SemverLessThanOperator(),
    'semver_lte': SemverLessThanOrEqualOperator(),
  };

  bool evaluateBooleanExpr(dynamic expr, Map<String?, dynamic> vars) {
    final evaluator = ExprEvaluator(_operators, vars);

    return evaluator.booleanConvert(evaluator.evaluate(expr));
  }

  dynamic evaluateExpr(dynamic expr, Map<String?, dynamic> vars) {
    final evaluator = ExprEvaluator(_operators, vars);

    return evaluator.evaluate(expr);
  }
}
