/*
 * Copyright (c) 2015 Andrew Kelley
 *
 * This file is part of zig, which is MIT licensed.
 * See http://opensource.org/licenses/MIT
 */


/*
 * The point of this file is to contain all the LLVM C++ API interaction so that:
 * 1. The compile time of other files is kept under control.
 * 2. Provide a C interface to the LLVM functions we need for self-hosting purposes.
 * 3. Prevent C++ from infecting the rest of the project.
 */

#include "zig_llvm.h"

#if __GNUC__ >= 9
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Winit-list-lifetime"
#endif

#include <llvm/Analysis/AliasAnalysis.h>
#include <llvm/Analysis/TargetLibraryInfo.h>
#include <llvm/Analysis/TargetTransformInfo.h>
#include <llvm/Bitcode/BitcodeWriter.h>
#include <llvm/IR/DiagnosticInfo.h>
#include <llvm/IR/InlineAsm.h>
#include <llvm/IR/Instructions.h>
#include <llvm/IR/LegacyPassManager.h>
#include <llvm/IR/Module.h>
#include <llvm/IR/OptBisect.h>
#include <llvm/IR/PassManager.h>
#include <llvm/IR/Verifier.h>
#include <llvm/InitializePasses.h>
#include <llvm/MC/TargetRegistry.h>
#include <llvm/Passes/OptimizationLevel.h>
#include <llvm/Passes/PassBuilder.h>
#include <llvm/Passes/StandardInstrumentations.h>
#include <llvm/Object/Archive.h>
#include <llvm/Object/ArchiveWriter.h>
#include <llvm/PassRegistry.h>
#include <llvm/Support/CommandLine.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/Program.h>
#include <llvm/Support/Process.h>
#include <llvm/Support/TimeProfiler.h>
#include <llvm/Support/Timer.h>
#include <llvm/Support/raw_ostream.h>
#include <llvm/Target/TargetMachine.h>
#include <llvm/Target/TargetOptions.h>
#include <llvm/Target/CodeGenCWrappers.h>
#include <llvm/Transforms/IPO.h>
#include <llvm/Transforms/IPO/AlwaysInliner.h>
#include <llvm/Transforms/Instrumentation/ThreadSanitizer.h>
#include <llvm/Transforms/Instrumentation/SanitizerCoverage.h>
#include <llvm/Transforms/Scalar.h>
#include <llvm/Transforms/Utils.h>
#include <llvm/Transforms/Utils/AddDiscriminators.h>
#include <llvm/Transforms/Utils/CanonicalizeAliases.h>
#include <llvm/Transforms/Utils/NameAnonGlobals.h>

#include <lld/Common/Driver.h>

#if __GNUC__ >= 9
#pragma GCC diagnostic pop
#endif

#include <new>

#include <array>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

using namespace llvm;

#ifndef NDEBUG
static const bool assertions_on = true;
#else
static const bool assertions_on = false;
#endif

static bool zigLLVMSetError(char **error_message, const std::string &message) {
    *error_message = strdup(message.c_str());
    return true;
}

static bool zigLLVMEnvFlagEnabled(const char *name) {
    std::optional<std::string> value = sys::Process::GetEnv(name);
    if (!value)
        return false;
    return *value == "1" || *value == "true" || *value == "TRUE" || *value == "yes" || *value == "YES";
}

enum class ZigLLVMZllvmPipeline {
    PostOpt,
    PreOpt,
};

struct ZigLLVMZllvmHook {
    ZigLLVMZllvmPipeline pipeline;
    std::string mode;
    std::string case_id;
    std::string wrapper;
    std::string passes;
};

static std::string zigLLVMEnvString(const char *name) {
    std::optional<std::string> value = sys::Process::GetEnv(name);
    if (!value)
        return "";
    return *value;
}

static const char *zigLLVMZllvmPipelineName(ZigLLVMZllvmPipeline pipeline) {
    switch (pipeline) {
        case ZigLLVMZllvmPipeline::PostOpt:
            return "postopt";
        case ZigLLVMZllvmPipeline::PreOpt:
            return "preopt";
    }
    return "unknown";
}

static bool zigLLVMLocalAcceptedPipelineForMode(const std::string &mode, std::string *passes) {
    if (mode == "ReleaseFast") {
        *passes = "zig-release-fast-accepted";
        return true;
    }
    if (mode == "ReleaseSafe") {
        *passes = "zig-release-safe-accepted";
        return true;
    }
    if (mode == "ReleaseSmall") {
        *passes = "zig-release-small-accepted";
        return true;
    }
    return false;
}

static bool zigLLVMResolveZllvmHook(ZigLLVMZllvmHook *hook, char **error_message) {
    std::string pipeline = zigLLVMEnvString("ZLLVM_PIPELINE");
    if (pipeline.empty() || pipeline == "postopt") {
        hook->pipeline = ZigLLVMZllvmPipeline::PostOpt;
    } else if (pipeline == "preopt") {
        hook->pipeline = ZigLLVMZllvmPipeline::PreOpt;
    } else {
        return zigLLVMSetError(error_message,
            "ZLLVM_PIPELINE must be postopt or preopt when ZIG_USE_ZLLVM_OBJECT=1");
    }

    hook->mode = zigLLVMEnvString("ZLLVM_ZIG_MODE");
    hook->case_id = zigLLVMEnvString("ZLLVM_CASE_ID");
    hook->wrapper = zigLLVMEnvString("ZLLVM_WRAPPER");
    hook->passes.clear();

    if (hook->pipeline == ZigLLVMZllvmPipeline::PreOpt) {
        if (!zigLLVMLocalAcceptedPipelineForMode(hook->mode, &hook->passes)) {
            std::string message = "ZLLVM_PIPELINE=preopt requires ZLLVM_ZIG_MODE=ReleaseFast|ReleaseSafe|ReleaseSmall";
            if (!hook->mode.empty()) {
                message += " mode=";
                message += hook->mode;
            }
            return zigLLVMSetError(error_message, message);
        }
    }
    return false;
}

static bool zigLLVMShouldUseZllvmObject(const ZigLLVMEmitOptions *options, const Triple &target_triple,
    char **error_message)
{
    if (!zigLLVMEnvFlagEnabled("ZIG_USE_ZLLVM_OBJECT"))
        return false;
    if (!options->bin_filename)
        return false;
    if (options->lto != ZigLLVMThinOrFullLTOPhase_None) {
        zigLLVMSetError(error_message, "ZIG_USE_ZLLVM_OBJECT=1 does not support LTO object emission");
        return false;
    }
    if (options->asm_filename) {
        zigLLVMSetError(error_message, "ZIG_USE_ZLLVM_OBJECT=1 supports object emission only, not simultaneous assembly emission");
        return false;
    }
    if (target_triple.getArch() != Triple::x86_64 || !target_triple.isOSLinux()) {
        std::string message = "ZIG_USE_ZLLVM_OBJECT=1 only supports x86_64 Linux object emission; target=";
        message += target_triple.str();
        zigLLVMSetError(error_message, message);
        return false;
    }
    return true;
}

static bool zigLLVMWriteZllvmMarker(const ZigLLVMZllvmHook &hook, const char *ir_path, const char *object_path,
    const Triple &target_triple, StringRef zllvm_target)
{
    if (std::optional<std::string> marker_path = sys::Process::GetEnv("ZLLVM_MARKER_PATH")) {
        if (!marker_path->empty()) {
            if (FILE *marker = fopen(marker_path->c_str(), "a")) {
                fprintf(marker,
                    "pipeline=%s zllvm_passes=%s target=%s zig_target=%s object=%s ir=%s case_id=%s wrapper=%s mode=%s\n",
                    zigLLVMZllvmPipelineName(hook.pipeline),
                    hook.passes.c_str(),
                    zllvm_target.str().c_str(),
                    target_triple.str().c_str(),
                    object_path,
                    ir_path,
                    hook.case_id.c_str(),
                    hook.wrapper.c_str(),
                    hook.mode.c_str());
                fclose(marker);
            }
        }
    }
    return false;
}

static bool zigLLVMRunZllvmCommand(StringRef label, StringRef program, ArrayRef<StringRef> args,
    const char *stdout_path, std::string *err_msg, bool *execution_failed, int *return_code)
{
    (void)label;
    std::array<std::optional<StringRef>, 3> redirects = {
        std::nullopt,
        StringRef(stdout_path),
        std::nullopt,
    };
    *return_code = sys::ExecuteAndWait(
        program,
        args,
        std::nullopt,
        ArrayRef<std::optional<StringRef>>(redirects),
        0,
        0,
        err_msg,
        execution_failed);
    return !*execution_failed && *return_code == 0;
}

static std::string zigLLVMFormatZllvmFailure(const ZigLLVMZllvmHook &hook, const char *failure_category,
    const char *ir_path, const char *object_path, const Triple &target_triple, StringRef command,
    bool execution_failed, int rc, const std::string &err_msg)
{
    std::string message = "z_llvm object emission failed";
    message += " failure_category=";
    message += failure_category;
    message += " pipeline=";
    message += zigLLVMZllvmPipelineName(hook.pipeline);
    message += " mode=";
    message += hook.mode;
    message += " case_id=";
    message += hook.case_id;
    message += " wrapper=";
    message += hook.wrapper;
    message += " ir=";
    message += ir_path;
    message += " obj=";
    message += object_path;
    message += " target=";
    message += target_triple.str();
    message += " command=";
    message += command.str();
    if (execution_failed)
        message += " execution_failed=true";
    message += " exit_code=";
    message += std::to_string(rc);
    if (!err_msg.empty()) {
        message += " error=";
        message += err_msg;
    }
    return message;
}

static bool zigLLVMRunZllvmObject(const char *ir_path, const char *object_path, const char *optimized_ir_path,
    const Triple &target_triple, const ZigLLVMZllvmHook &hook, char **error_message)
{
    std::optional<std::string> zllvm_exe = sys::Process::GetEnv("ZLLVM_EXE");
    if (!zllvm_exe || zllvm_exe->empty()) {
        return zigLLVMSetError(error_message,
            "ZIG_USE_ZLLVM_OBJECT=1 requires ZLLVM_EXE=/path/to/z_llvm for object emission");
    }

    std::string zllvm_target = "x86_64-unknown-linux-gnu";
    std::string target_arg = "--target=";
    target_arg += zllvm_target;
    const char *object_input_ir = ir_path;
    if (hook.pipeline == ZigLLVMZllvmPipeline::PreOpt) {
        std::string passes_arg = "--passes=";
        passes_arg += hook.passes;
        std::array<StringRef, 4> opt_args = {
            StringRef(*zllvm_exe),
            StringRef(passes_arg),
            StringRef("--input-limit=67108864"),
            StringRef(ir_path),
        };
        std::string err_msg;
        bool execution_failed = false;
        int rc = 0;
        std::string command = *zllvm_exe + " " + passes_arg + " --input-limit=67108864 " + ir_path;
        if (!zigLLVMRunZllvmCommand(StringRef("z_llvm optimize"), StringRef(*zllvm_exe),
            ArrayRef<StringRef>(opt_args), optimized_ir_path, &err_msg, &execution_failed, &rc))
        {
            return zigLLVMSetError(error_message, zigLLVMFormatZllvmFailure(hook, "optimizer",
                ir_path, object_path, target_triple, StringRef(command), execution_failed, rc, err_msg));
        }
        object_input_ir = optimized_ir_path;
    }

    std::array<StringRef, 5> emit_args = {
        StringRef(*zllvm_exe),
        StringRef("--emit=obj"),
        StringRef(target_arg),
        StringRef("--input-limit=67108864"),
        StringRef(object_input_ir),
    };
    std::string err_msg;
    bool execution_failed = false;
    int rc = 0;
    std::string emit_command = *zllvm_exe + " --emit=obj " + target_arg + " --input-limit=67108864 " + object_input_ir;
    if (zigLLVMRunZllvmCommand(StringRef("z_llvm object emit"), StringRef(*zllvm_exe),
        ArrayRef<StringRef>(emit_args), object_path, &err_msg, &execution_failed, &rc))
    {
        zigLLVMWriteZllvmMarker(hook, ir_path, object_path, target_triple, StringRef(zllvm_target));
        return false;
    }

    return zigLLVMSetError(error_message, zigLLVMFormatZllvmFailure(hook, "object",
        object_input_ir, object_path, target_triple, StringRef(emit_command), execution_failed, rc, err_msg));
}

LLVMTargetMachineRef ZigLLVMCreateTargetMachine(LLVMTargetRef T, const char *Triple,
    const char *CPU, const char *Features, LLVMCodeGenOptLevel Level, LLVMRelocMode Reloc,
    LLVMCodeModel CodeModel, bool function_sections, bool data_sections, ZigLLVMFloatABI float_abi,
    const char *abi_name, bool emulated_tls)
{
    std::optional<Reloc::Model> RM;
    switch (Reloc){
        case LLVMRelocStatic:
            RM = Reloc::Static;
            break;
        case LLVMRelocPIC:
            RM = Reloc::PIC_;
            break;
        case LLVMRelocDynamicNoPic:
            RM = Reloc::DynamicNoPIC;
            break;
        case LLVMRelocROPI:
            RM = Reloc::ROPI;
            break;
        case LLVMRelocRWPI:
            RM = Reloc::RWPI;
            break;
        case LLVMRelocROPI_RWPI:
            RM = Reloc::ROPI_RWPI;
            break;
        default:
            break;
    }

    bool JIT;
    std::optional<CodeModel::Model> CM = unwrap(CodeModel, JIT);

    CodeGenOptLevel OL;
    switch (Level) {
        case LLVMCodeGenLevelNone:
            OL = CodeGenOptLevel::None;
            break;
        case LLVMCodeGenLevelLess:
            OL = CodeGenOptLevel::Less;
            break;
        case LLVMCodeGenLevelAggressive:
            OL = CodeGenOptLevel::Aggressive;
            break;
        default:
            OL = CodeGenOptLevel::Default;
            break;
    }

    TargetOptions opt;

    opt.UseInitArray = true;
    opt.FunctionSections = function_sections;
    opt.DataSections = data_sections;
    switch (float_abi) {
        case ZigLLVMFloatABI_Default:
            opt.FloatABIType = FloatABI::Default;
            break;
        case ZigLLVMFloatABI_Soft:
            opt.FloatABIType = FloatABI::Soft;
            break;
        case ZigLLVMFloatABI_Hard:
            opt.FloatABIType = FloatABI::Hard;
            break;
    }

    if (abi_name != nullptr) {
        opt.MCOptions.ABIName = abi_name;
    }

    if (emulated_tls) {
        opt.EmulatedTLS = true;
    }

    TargetMachine *TM = reinterpret_cast<Target*>(T)->createTargetMachine(
        llvm::Triple(Triple),
        CPU,
        Features,
        opt,
        RM,
        CM,
        OL,
        JIT);

    return reinterpret_cast<LLVMTargetMachineRef>(TM);
}

namespace {
// LLVM's time profiler can provide a hierarchy view of the time spent
// in each component. It generates JSON report in Chrome's "Trace Event"
// format. So the report can be easily visualized by the Chrome browser.
struct TimeTracerRAII {
  // Granularity in ms
  unsigned TimeTraceGranularity;
  StringRef TimeTraceFile, OutputFilename;
  bool EnableTimeTrace;

  TimeTracerRAII(StringRef ProgramName, StringRef OF)
    : TimeTraceGranularity(500U),
      TimeTraceFile(std::getenv("ZIG_LLVM_TIME_TRACE_FILE")),
      OutputFilename(OF),
      EnableTimeTrace(!TimeTraceFile.empty()) {
    if (EnableTimeTrace) {
      if (const char *G = std::getenv("ZIG_LLVM_TIME_TRACE_GRANULARITY"))
        TimeTraceGranularity = (unsigned)std::atoi(G);

      llvm::timeTraceProfilerInitialize(TimeTraceGranularity, ProgramName);
    }
  }

  ~TimeTracerRAII() {
    if (EnableTimeTrace) {
      if (auto E = llvm::timeTraceProfilerWrite(TimeTraceFile, OutputFilename)) {
        handleAllErrors(std::move(E), [&](const StringError &SE) {
          errs() << SE.getMessage() << "\n";
        });
        return;
      }
      timeTraceProfilerCleanup();
    }
  }
};
} // end anonymous namespace

static SanitizerCoverageOptions getSanCovOptions(ZigLLVMCoverageOptions z) {
    SanitizerCoverageOptions o;
    o.CoverageType = (SanitizerCoverageOptions::Type)z.CoverageType;
    o.IndirectCalls = z.IndirectCalls;
    o.TraceBB = z.TraceBB;
    o.TraceCmp = z.TraceCmp;
    o.TraceDiv = z.TraceDiv;
    o.TraceGep = z.TraceGep;
    o.Use8bitCounters = z.Use8bitCounters;
    o.TracePC = z.TracePC;
    o.TracePCGuard = z.TracePCGuard;
    o.Inline8bitCounters = z.Inline8bitCounters;
    o.InlineBoolFlag = z.InlineBoolFlag;
    o.PCTable = z.PCTable;
    o.NoPrune = z.NoPrune;
    o.StackDepth = z.StackDepth;
    o.TraceLoads = z.TraceLoads;
    o.TraceStores = z.TraceStores;
    o.CollectControlFlow = z.CollectControlFlow;
    return o;
}

ZIG_EXTERN_C bool ZigLLVMTargetMachineEmitToFile(LLVMTargetMachineRef targ_machine_ref, LLVMModuleRef module_ref,
    char **error_message, const ZigLLVMEmitOptions *options)
{
    *error_message = nullptr;
    TimePassesIsEnabled = options->time_report_out != nullptr;

    raw_fd_ostream *dest_asm_ptr = nullptr;
    raw_fd_ostream *dest_bin_ptr = nullptr;
    raw_fd_ostream *dest_bitcode_ptr = nullptr;
    Module &llvm_module = *unwrap(module_ref);
    Triple target_triple(llvm_module.getTargetTriple());
    const bool use_zllvm_object = zigLLVMShouldUseZllvmObject(options, target_triple, error_message);
    if (*error_message != nullptr) {
        return true;
    }
    ZigLLVMZllvmHook zllvm_hook = {};
    if (use_zllvm_object && zigLLVMResolveZllvmHook(&zllvm_hook, error_message)) {
        return true;
    }

    if (options->asm_filename) {
        std::error_code EC;
        dest_asm_ptr = new(std::nothrow) raw_fd_ostream(options->asm_filename, EC, sys::fs::OF_None);
        if (EC) {
            *error_message = strdup((const char *)StringRef(EC.message()).bytes_begin());
            return true;
        }
    }
    if (options->bin_filename && !use_zllvm_object) {
        std::error_code EC;
        dest_bin_ptr = new(std::nothrow) raw_fd_ostream(options->bin_filename, EC, sys::fs::OF_None);
        if (EC) {
            *error_message = strdup((const char *)StringRef(EC.message()).bytes_begin());
            return true;
        }
    }
    if (options->bitcode_filename) {
        std::error_code EC;
        dest_bitcode_ptr = new(std::nothrow) raw_fd_ostream(options->bitcode_filename, EC, sys::fs::OF_None);
        if (EC) {
            *error_message = strdup((const char *)StringRef(EC.message()).bytes_begin());
            return true;
        }
    }

    std::unique_ptr<raw_fd_ostream> dest_asm(dest_asm_ptr),
                                    dest_bin(dest_bin_ptr),
                                    dest_bitcode(dest_bitcode_ptr);


    auto PID = sys::Process::getProcessId();
    std::string ProcName = "zig-";
    ProcName += std::to_string(PID);
    TimeTracerRAII TimeTracer(ProcName,
                              options->bin_filename? options->bin_filename : options->asm_filename);

    TargetMachine &target_machine = *reinterpret_cast<TargetMachine*>(targ_machine_ref);

    if (options->allow_fast_isel) {
        target_machine.setO0WantsFastISel(true);
    } else {
        target_machine.setFastISel(false);
    }

    if (!options->allow_machine_outliner) {
        target_machine.setMachineOutliner(false);
    }

    // Pipeline configurations
    PipelineTuningOptions pipeline_opts;
    pipeline_opts.LoopUnrolling = !options->is_debug;
    pipeline_opts.SLPVectorization = !options->is_debug;
    pipeline_opts.LoopVectorization = false; // https://github.com/llvm/llvm-project/issues/186922
    pipeline_opts.LoopInterleaving = !options->is_debug;
    pipeline_opts.MergeFunctions = !options->is_debug;

    // Instrumentations
    PassInstrumentationCallbacks instr_callbacks;
    StandardInstrumentations std_instrumentations(llvm_module.getContext(), false);
    std_instrumentations.registerCallbacks(instr_callbacks);

    std::optional<PGOOptions> opt_pgo_options = {};
    PassBuilder pass_builder(&target_machine, pipeline_opts,
                             opt_pgo_options, &instr_callbacks);

    LoopAnalysisManager loop_am;
    FunctionAnalysisManager function_am;
    CGSCCAnalysisManager cgscc_am;
    ModuleAnalysisManager module_am;

    // Register the AA manager first so that our version is the one used
    function_am.registerPass([&] {
      return pass_builder.buildDefaultAAPipeline();
    });

    auto tlii = std::make_unique<TargetLibraryInfoImpl>(target_triple);
    function_am.registerPass([&] { return TargetLibraryAnalysis(*tlii); });

    // Initialize the AnalysisManagers
    pass_builder.registerModuleAnalyses(module_am);
    pass_builder.registerCGSCCAnalyses(cgscc_am);
    pass_builder.registerFunctionAnalyses(function_am);
    pass_builder.registerLoopAnalyses(loop_am);
    pass_builder.crossRegisterProxies(loop_am, function_am, cgscc_am, module_am);

    pass_builder.registerPipelineStartEPCallback([&](ModulePassManager &module_pm, OptimizationLevel level) {
        // Verify the input
        if (assertions_on) {
            module_pm.addPass(VerifierPass());
        }

        if (!options->is_debug) {
            module_pm.addPass(createModuleToFunctionPassAdaptor(AddDiscriminatorsPass()));
        }
    });

    const bool early_san = options->is_debug;

    pass_builder.registerOptimizerEarlyEPCallback([&](ModulePassManager &module_pm, OptimizationLevel level, ThinOrFullLTOPhase lto_phase) {
        if (early_san) {
            // Code coverage instrumentation.
            if (options->sancov) {
                module_pm.addPass(SanitizerCoveragePass(getSanCovOptions(options->coverage)));
            }

            // Thread sanitizer
            if (options->tsan) {
                module_pm.addPass(ModuleThreadSanitizerPass());
                module_pm.addPass(createModuleToFunctionPassAdaptor(ThreadSanitizerPass()));
            }
        }
    });

    pass_builder.registerOptimizerLastEPCallback([&](ModulePassManager &module_pm, OptimizationLevel level, ThinOrFullLTOPhase lto_phase) {
        if (!early_san) {
            // Code coverage instrumentation.
            if (options->sancov) {
                module_pm.addPass(SanitizerCoveragePass(getSanCovOptions(options->coverage)));
            }

            // Thread sanitizer
            if (options->tsan) {
                module_pm.addPass(ModuleThreadSanitizerPass());
                module_pm.addPass(createModuleToFunctionPassAdaptor(ThreadSanitizerPass()));
            }
        }

        // Verify the output
        if (assertions_on) {
            module_pm.addPass(VerifierPass());
        }
    });

    ModulePassManager module_pm;
    OptimizationLevel opt_level;
    // Setting up the optimization level
    if (options->is_debug)
      opt_level = OptimizationLevel::O0;
    else if (options->is_small)
      opt_level = OptimizationLevel::Oz;
    else
      opt_level = OptimizationLevel::O3;

    // Initialize the PassManager
    if (opt_level == OptimizationLevel::O0) {
      module_pm = pass_builder.buildO0DefaultPipeline(opt_level, static_cast<ThinOrFullLTOPhase>(options->lto));
    } else if (options->lto) {
      module_pm = pass_builder.buildLTOPreLinkDefaultPipeline(opt_level);
    } else {
      module_pm = pass_builder.buildPerModuleDefaultPipeline(opt_level);
    }

    // Unfortunately we don't have new PM for code generation
    legacy::PassManager codegen_pm;
    codegen_pm.add(
      createTargetTransformInfoWrapperPass(target_machine.getTargetIRAnalysis()));

    if (dest_bin && !options->lto) {
        if (target_machine.addPassesToEmitFile(codegen_pm, *dest_bin, nullptr, CodeGenFileType::ObjectFile)) {
            *error_message = strdup("TargetMachine can't emit an object file");
            return true;
        }
    }
    if (dest_asm) {
        if (target_machine.addPassesToEmitFile(codegen_pm, *dest_asm, nullptr, CodeGenFileType::AssemblyFile)) {
            *error_message = strdup("TargetMachine can't emit an assembly file");
            return true;
        }
    }

    if (use_zllvm_object) {
        std::string zllvm_ir_path_storage;
        std::string zllvm_optimized_ir_path_storage;
        const bool preopt = zllvm_hook.pipeline == ZigLLVMZllvmPipeline::PreOpt;
        const char *zllvm_ir_path = preopt ? nullptr : options->llvm_ir_filename;
        if (zllvm_ir_path == nullptr) {
            zllvm_ir_path_storage = options->bin_filename;
            zllvm_ir_path_storage += preopt ? ".zllvm.preopt.ll" : ".zllvm.ll";
            zllvm_ir_path = zllvm_ir_path_storage.c_str();
        }
        zllvm_optimized_ir_path_storage = options->bin_filename;
        zllvm_optimized_ir_path_storage += ".zllvm.optimized.ll";
        const char *zllvm_optimized_ir_path = zllvm_optimized_ir_path_storage.c_str();

        if (preopt) {
            if (LLVMPrintModuleToFile(module_ref, zllvm_ir_path, error_message)) {
                return true;
            }
        } else {
            // Optimization phase
            module_pm.run(llvm_module, module_am);
            if (LLVMPrintModuleToFile(module_ref, zllvm_ir_path, error_message)) {
                return true;
            }
        }
        if (zigLLVMRunZllvmObject(zllvm_ir_path, options->bin_filename, zllvm_optimized_ir_path,
            target_triple, zllvm_hook, error_message))
        {
            return true;
        }
    } else {
        // Optimization phase
        module_pm.run(llvm_module, module_am);

        // Code generation phase
        codegen_pm.run(llvm_module);

        if (options->llvm_ir_filename) {
            if (LLVMPrintModuleToFile(module_ref, options->llvm_ir_filename, error_message)) {
                return true;
            }
        }

        if (dest_bin && options->lto) {
            WriteBitcodeToFile(llvm_module, *dest_bin);
        }
    }

    if (dest_bitcode) {
        WriteBitcodeToFile(llvm_module, *dest_bitcode);
    }

    // This must only happen once we know we've succeeded and will be returning `false`, because
    // this code `malloc`s memory which will become owned by the caller (in Zig code).
    if (options->time_report_out != nullptr) {
        std::string out_str;
        auto os = raw_string_ostream(out_str);
        TimerGroup::printAll(os);
        TimerGroup::clearAll();
        auto c_str = (char *)malloc(out_str.length() + 1);
        strcpy(c_str, out_str.c_str());
        *options->time_report_out = c_str;
    }
    return false;
}

void ZigLLVMSetOptBisectLimit(LLVMContextRef context_ref, int limit) {
    static OptBisect opt_bisect;
    opt_bisect.setIntervals({0, limit});
    unwrap(context_ref)->setOptPassGate(opt_bisect);
}

struct ZigDiagnosticHandler : public DiagnosticHandler {
    bool BrokenDebugInfo;
    ZigDiagnosticHandler() : BrokenDebugInfo(false) {}
    bool handleDiagnostics(const DiagnosticInfo &DI) override {
        // This dyn_cast should be casting to DiagnosticInfoIgnoringInvalidDebugMetadata
        // but DiagnosticInfoIgnoringInvalidDebugMetadata is treated as DiagnosticInfoDebugMetadataVersion
        // because of a bug in LLVM (see https://github.com/ziglang/zig/issues/19161).
        // After this is fixed add an additional check for DiagnosticInfoIgnoringInvalidDebugMetadata
        // but don't remove the current one as both indicate that debug info is broken.
        if (auto *Remark = dyn_cast<DiagnosticInfoDebugMetadataVersion>(&DI)) {
            BrokenDebugInfo = true;
        }
        return false;
    }
};

void ZigLLVMEnableBrokenDebugInfoCheck(LLVMContextRef context_ref) {
    unwrap(context_ref)->setDiagnosticHandler(std::make_unique<ZigDiagnosticHandler>());
}

bool ZigLLVMGetBrokenDebugInfo(LLVMContextRef context_ref) {
    return ((const ZigDiagnosticHandler*)
        unwrap(context_ref)->getDiagHandlerPtr())->BrokenDebugInfo;
}

void ZigLLVMParseCommandLineOptions(size_t argc, const char *const *argv) {
    cl::ParseCommandLineOptions(argc, argv);
}

bool ZigLLVMWriteArchive(const char *archive_name, const char **file_names, size_t file_name_count,
    ZigLLVMArchiveKind archive_kind, size_t *err_file_index_out, char **err_msg_out)
{
    SmallVector<NewArchiveMember, 4> new_members;
    for (size_t i = 0; i < file_name_count; i += 1) {
        Expected<NewArchiveMember> new_member = NewArchiveMember::getFile(file_names[i], true);
        Error err = new_member.takeError();
        if (err) {
            *err_file_index_out = i;
            const std::string msg = toString(std::move(err));
            *err_msg_out = (char *)malloc(msg.length() + 1);
            strcpy(*err_msg_out, msg.c_str());
            return true;
        }
        new_members.push_back(std::move(*new_member));
    }
    Error err = writeArchive(archive_name, new_members,
        SymtabWritingMode::NormalSymtab, static_cast<object::Archive::Kind>(archive_kind), true, false, nullptr);

    if (err) {
        *err_file_index_out = file_name_count;
        const std::string msg = toString(std::move(err));
        *err_msg_out = (char *)malloc(msg.length() + 1);
        strcpy(*err_msg_out, msg.c_str());
        return true;
    }

    return false;
}

// The header file in LLD 16 exposed these functions. As of 17 they are only
// exposed via a macro ("LLD_HAS_DRIVER") which I have copied and pasted the
// body of here so that you don't have to wonder what it is doing.
namespace lld {
    namespace coff {
        bool link(llvm::ArrayRef<const char *> args, llvm::raw_ostream &stdoutOS,
                llvm::raw_ostream &stderrOS, bool exitEarly, bool disableOutput);
    }
    namespace elf {
        bool link(llvm::ArrayRef<const char *> args, llvm::raw_ostream &stdoutOS,
                llvm::raw_ostream &stderrOS, bool exitEarly, bool disableOutput);
    }
    namespace wasm {
        bool link(llvm::ArrayRef<const char *> args, llvm::raw_ostream &stdoutOS,
                llvm::raw_ostream &stderrOS, bool exitEarly, bool disableOutput);
    }
}

bool ZigLLDLinkCOFF(int argc, const char **argv, bool can_exit_early, bool disable_output) {
    std::vector<const char *> args(argv, argv + argc);
    return lld::coff::link(args, llvm::outs(), llvm::errs(), can_exit_early, disable_output);
}

bool ZigLLDLinkELF(int argc, const char **argv, bool can_exit_early, bool disable_output) {
    std::vector<const char *> args(argv, argv + argc);
    return lld::elf::link(args, llvm::outs(), llvm::errs(), can_exit_early, disable_output);
}

bool ZigLLDLinkWasm(int argc, const char **argv, bool can_exit_early, bool disable_output) {
    std::vector<const char *> args(argv, argv + argc);
    return lld::wasm::link(args, llvm::outs(), llvm::errs(), can_exit_early, disable_output);
}

static_assert((FloatABI::ABIType)ZigLLVMFloatABI_Default == FloatABI::ABIType::Default, "");
static_assert((FloatABI::ABIType)ZigLLVMFloatABI_Soft == FloatABI::ABIType::Soft, "");
static_assert((FloatABI::ABIType)ZigLLVMFloatABI_Hard == FloatABI::ABIType::Hard, "");

static_assert((object::Archive::Kind)ZigLLVMArchiveKind_GNU == object::Archive::Kind::K_GNU, "");
static_assert((object::Archive::Kind)ZigLLVMArchiveKind_GNU64 == object::Archive::Kind::K_GNU64, "");
static_assert((object::Archive::Kind)ZigLLVMArchiveKind_BSD == object::Archive::Kind::K_BSD, "");
static_assert((object::Archive::Kind)ZigLLVMArchiveKind_DARWIN == object::Archive::Kind::K_DARWIN, "");
static_assert((object::Archive::Kind)ZigLLVMArchiveKind_DARWIN64 == object::Archive::Kind::K_DARWIN64, "");
static_assert((object::Archive::Kind)ZigLLVMArchiveKind_COFF == object::Archive::Kind::K_COFF, "");
static_assert((object::Archive::Kind)ZigLLVMArchiveKind_AIXBIG == object::Archive::Kind::K_AIXBIG, "");
